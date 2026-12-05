{-# LANGUAGE StrictData                 #-}
{-# LANGUAGE GeneralizedNewtypeDeriving #-}
{-# LANGUAGE InstanceSigs               #-}
{-# LANGUAGE TemplateHaskell            #-}
{-# LANGUAGE ScopedTypeVariables        #-}
{-# LANGUAGE DeriveGeneric              #-}
{-# LANGUAGE DerivingVia                #-}
{-# LANGUAGE FlexibleContexts           #-}
{-# LANGUAGE MultiParamTypeClasses      #-}
{-# LANGUAGE TypeFamilies               #-}
{-# LANGUAGE UndecidableInstances       #-}
{-# LANGUAGE DataKinds                  #-}
{-# LANGUAGE OverloadedStrings          #-}
{-# LANGUAGE TypeApplications           #-}

module App
  ( State(..),
    AppM(..),
    Config (..),
    runAppM,
    -- forkAppM
    forkAppM,
    runJobWithCleanup,
    WorkerStatus(..)
  ) where



import Katip
import Control.Applicative (pure)
import Data.Monoid (mempty)
import Data.Int (Int64, Int32)
import Control.Monad (void)
import Servant (Handler, ServerError)
import Hasql.Pool (Pool)
import Data.Text (Text, pack)
import Control.Lens
import GHC.Generics (Generic)
import Data.Aeson.TH
import Control.Monad.Catch
import Control.Monad.Time
import Network.HTTP.Client (Manager)
import qualified Data.Text as T
import qualified Data.HashMap.Strict as HM
import qualified Data.Map.Strict as M
import Control.Monad.Trans.Control
import Control.Monad.Base
import Control.Monad.IO.Class (liftIO)
import Control.Monad.Except (runExceptT)
import Control.Monad.RWS (runRWST)
import Data.Time (UTCTime)
import qualified Data.HashSet as HS
import Control.Concurrent (MVar)
import Data.UUID (UUID)
import Data.Char (toLower)
import Control.Monad.Reader.Class (ask)
import Control.Monad.State.Class (get)
import Control.Concurrent (forkIO)
import Control.Concurrent.STM.TMVar (TMVar)
import Control.Monad.Except (MonadError, ExceptT)
import Language.Haskell.TH (loc_module, location)
import Data.Aeson (Value, FromJSON, parseJSON, withObject, (.:))
import Control.Monad.RWS (RWST (..), MonadState, withRWST) -- Important
import Control.Monad.Reader (MonadIO, MonadReader, ReaderT, asks, local)
import Control.Concurrent.STM (TVar, TChan, readTVar, modifyTVar', atomically, readTChan, writeTChan, writeTVar, newTVarIO)


-- import Control.Concurrent.STM (TVar, newTVarIO, readTVar, writeTVar, atomically)
-- import Control.Monad.IO.Class (liftIO)
import qualified Control.Exception.Lifted as ExLifted


-- This will be our mutable, thread-safe state.
-- It holds the SDEK token and its expiry time.
data State = State
  { _test :: Int
  }


-- | AppState holds all the shared, read-only resources for our application.
data Config = Config
  { _appDBPool               :: Pool
  , _appLogEnv               :: LogEnv
  , _configHttpManager       :: Manager
  , _configTelegramBotToken  :: !Text
  , _configTelegramChannelId :: !Text
  , _configSideCarUrl        :: !Text
  , _configStorageRoot       :: !FilePath
  }

makeLenses ''Config

-- The 'AppM' Monad is now an RWST stack over Handler
-- R: Reader for Config (read-only)
-- W: Writer for logs (we can use a list of Text for simplicity)
-- S: State for AppState (read-write)
newtype AppM a = AppM
  { unAppM :: RWST Config [Text] (TVar State) (ExceptT ServerError IO) a
  } deriving
      ( Functor
      , Applicative
      , Monad
      , MonadIO
      , MonadReader Config         -- Can read from 'Config'
      , MonadState (TVar State) -- Can read/write the TVar 'AppState'
      , MonadError ServerError     -- Can throw Servant errors
      , MonadThrow -- New
      , MonadCatch -- New
      , MonadTime
      )
    via (RWST Config [Text] (TVar State) (ExceptT ServerError IO))

-- === MANUAL INSTANCES for MonadBaseControl ===

-- INSTANCE 1: MonadBase IO AppM
-- This instance teaches the compiler how to get from the base monad (IO)
-- into our AppM stack. It's the superclass required by MonadBaseControl.
instance MonadBase IO AppM where
    -- Lifting from the base is just lifting from IO.
    liftBase = liftIO

-- INSTANCE 2: MonadBaseControl IO AppM
-- This is the core instance. It teaches the compiler how to "unlift" AppM
-- back down to IO, run an action, and restore the monadic state.
instance MonadBaseControl IO AppM where
    -- The state of the monadic computation is the same as the state of the inner stack.
    type StM AppM a = StM (RWST Config [Text] (TVar State) (ExceptT ServerError IO)) a

    -- How to lift an action that operates in the base monad.
    -- We are delegating this to the instance for RWST, just wrapping/unwrapping our newtype.
    liftBaseWith f = AppM $ liftBaseWith $ \runInBase -> f (runInBase . unAppM)

    -- How to restore the monadic state.
    -- Again, we just delegate to the underlying RWST instance.
    restoreM = AppM . restoreM

-- | INSTANCE FOR KATIP LOGGING (Corrected for RWST)
instance Katip AppM where
  getLogEnv = asks _appLogEnv
  -- We still use a lens to modify OUR OWN Config type. This part is correct.
  localLogEnv f (AppM m) = AppM $ withRWST (\r s -> (over appLogEnv f r, s)) m

-- This is the correct, simple implementation for a monad stack like ours
-- that does not manage its own separate log context.
instance KatipContext AppM where
  -- Get the current context and namespace. Since we don't store them, they are empty.
  getKatipContext   = pure mempty
  getKatipNamespace = pure mempty
  -- Locally modify the context/namespace for a computation 'm'.
  -- Because our monad doesn't have a place to store this information,
  -- we simply run the original computation 'm' without changing anything.
  -- Katip's internal machinery will handle the rest.
  localKatipContext _ m = m
  localKatipNamespace _ m = m

  -- ADD THIS RUNNER FUNCTION: This is our bridge from AppM to IO
-- It will be used by main to run the workers.
runAppM :: Config -> TVar State -> AppM a -> IO (Either ServerError a)
runAppM config stateTVar appM =
  -- Unwind the monad stack to get to the base IO.
  runExceptT . fmap (\(a, _, _) -> a) $ runRWST (unAppM appM) config stateTVar



-- | Forks an AppM action into a separate thread. This is for "fire-and-forget"
--   tasks where we do not need the result. It ensures any exceptions in the
--   background thread are caught and logged, preventing them from crashing the server.
forkAppM :: AppM () -> AppM ()
forkAppM action = do
  -- We need the application's config/environment to run the action in the new thread.
  config <- ask
  state <- get
  liftIO $ void $ forkIO $ do
    -- 'try' will catch any synchronous exception.
    eResult <- try (runAppM config state action) -- 'runAppM' is your function to execute AppM in IO.
    case eResult of
      Right (Right _) -> pure () -- Success
      Right (Left serverErr) ->
        -- The AppM action resulted in a business logic error. Log it.
        putStrLn $ "Error in forked thread (AppM): " ++ show serverErr
      Left (ex :: SomeException) ->
        -- The IO action itself threw a raw exception. Log it.
        putStrLn $ "Exception in forked thread (IO): " ++ show ex


-- | A simple flag to track the outcome of the worker.
data WorkerStatus = InProgress | Succeeded | Failed
  deriving (Eq)


-- This is the code you would put inside your 'async' block
runJobWithCleanup :: AppM () -> AppM ()
runJobWithCleanup job = do
    -- 1. Create a status flag, initialized to 'InProgress'.
    statusVar <- liftIO $ newTVarIO InProgress

    -- 2. Define the main action and the cleanup action.
    let mainAction = do
            -- Use 'try' to catch synchronous exceptions *within* the job.
            eResult <- ExLifted.try job
            
            -- If it completes (even with a logical error), it's a 'success' in terms of execution.
            -- A crash (async exception) will prevent this line from being reached.
            liftIO $ atomically $ writeTVar statusVar Succeeded
            
            -- Handle the logical result
            case eResult of
                Left (ex :: SomeException) -> do
                    $(logTM) ErrorS $ "Job failed with synchronous exception: " <> ls (show ex)
                    liftIO $ atomically $ writeTVar statusVar Failed -- <-- SET FAILED
                Right _ -> do
                    $(logTM) InfoS "Job completed successfully."
                    liftIO $ atomically $ writeTVar statusVar Succeeded -- <-- SET SUCCEEDED

    let cleanupAction = do
            -- 3. The cleanup block runs no matter what.
            finalStatus <- liftIO $ atomically $ readTVar statusVar
            
            -- 4. Check the flag to determine what happened.
            if finalStatus == Succeeded
            then
                -- The job finished normally.
                $(logTM) DebugS "Cleanup: Job finished normally."
            else
                -- The job was killed by an asynchronous exception (e.g., timeout)
                -- or crashed before it could set the flag to Succeeded.
                $(logTM) WarningS $ "Cleanup: Job was terminated unexpectedly (e.g., by timeout or crash)."
                -- You could add logic here to put the job back on a queue for a retry.

    -- 5. Run the main action with the cleanup guaranteed by 'finally'.
    mainAction `ExLifted.finally` cleanupAction