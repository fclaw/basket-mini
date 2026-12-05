{-# LANGUAGE OverloadedStrings   #-}
{-# LANGUAGE TemplateHaskell     #-}
{-# LANGUAGE TypeApplications    #-}
{-# LANGUAGE FlexibleContexts    #-}
{-# LANGUAGE RecordWildCards     #-}
{-# LANGUAGE RankNTypes          #-}
{-# LANGUAGE ScopedTypeVariables #-}
{-# LANGUAGE TupleSections       #-}
{-# LANGUAGE DataKinds           #-}
{-# LANGUAGE OverloadedStrings   #-}

module Main (main) where


import Katip
import Network.Wai.Handler.Warp (run)
import Servant.Server
import Servant.API.Generic (toServant)
import qualified Hasql.Pool as Pool
import qualified Data.Text as T
import qualified Hasql.Pool.Config as Config
import Hasql.Connection.Setting (connection)
import Hasql.Connection.Setting.Connection (string)
import Control.Monad (void, when, forever, join)
import Control.Exception (finally, bracket, SomeException, throwIO, throwTo)
import Network.Wai.Middleware.Cors (simpleCors) -- Import the middleware
import Control.Monad.Error.Class (throwError)
import Data.Traversable (for)
import Control.Concurrent.STM (TVar, atomically, newTVarIO, newTChanIO, modifyTVar')
import Control.Monad.Except (runExceptT)
import Control.Monad.RWS (runRWST)
import Control.Monad.IO.Class (liftIO)
import Data.Proxy (Proxy (..))
import System.IO (stdout)
import Control.Monad.Catch (catch, throwM)
import Data.List (find)
import Network.HTTP.Client (newManager, Manager)
import Network.HTTP.Client.TLS (tlsManagerSettings)
import Control.Concurrent.Async.Lifted (async, waitAnyCatch, cancel, Async (..), waitCatch, AsyncCancelled (..))
import Data.Foldable (for_)
import Network.Wai.Middleware.Cors
import Network.Wai (Middleware)
import Network.HTTP.Types.Method (StdMethod(DELETE, PUT, PATCH), renderStdMethod)
import Control.Concurrent (threadDelay)
import System.Timeout (timeout)


import App
import Web.Handlers (apiHandlers) -- Import our top-level record of handlers
import qualified Config as GlobalCfg (loadConfig, Config(..))
import Web.API (basketMiniApiProxy)



data Workers = WebServer

instance Show Workers where
  show WebServer = "Web Server"


methodsCors :: Middleware
methodsCors = cors $ const (Just (simpleCorsResourcePolicy { corsMethods = map renderStdMethod [ DELETE, PUT, PATCH]}))

whenLeft :: Applicative m => Either a b -> (a -> m ()) -> m ()
whenLeft (Left x) f = f x
whenLeft _        _ = pure ()

showErrorInWorker worker res = whenLeft res $ \e -> error $ show worker <> " failed with a servant error: " <> show e

runForever delay worker = forever $ do worker; threadDelay (delay * 60 * 1000000)

-- This is the "natural transformation" that converts our 'AppM' into a 'Handler'
appToHandler :: forall a . Config -> TVar State -> AppM a -> Handler a
appToHandler config stateTVar appM = do
  -- Run the RWST computation
  -- It gives us the result 'a', the final state 's', and the writer output 'w'
  -- Define the handler for a catastrophic, unhandled exception
  let exceptionHandler (e :: SomeException) = do
       -- This is where we log the specific error
       $(logTM) EmergencyS $ logStr $ "FATAL: Unhandled exception reached the top-level handler: " <> show e
       throwM e
  let runMonadsStack = runRWST (unAppM (appM `catch` exceptionHandler)) config stateTVar
  let selRes (a, _, _) = a
  result <- liftIO $ runExceptT $ fmap selRes runMonadsStack
  -- Handle the result of the ExceptT
  whenLeft result throwError -- Propagate Servant errors
  let Right unwrap = result 
  return unwrap


-- | A helper function to set up and tear down the Katip LogEnv
withLogEnv :: Manager -> (LogEnv -> IO a) -> IO a
withLogEnv tlsManager action = do
  -- 1. Create a handle scribe that logs to stdout.
  --    'makeHandleScribe' takes a handle, severity level, and verbosity.
  --    'ColorIfTerminal' will colorize logs if writing to a TTY.
  --    'V2' is a good default verbosity level.
  handleScribe <- mkHandleScribe ColorIfTerminal stdout (permitItem DebugS) V2

  -- 2. Create the initial LogEnv.
  --    "basket-mini" is the application name.
  --    "production" is the environment name.
  --    These will be part of every log message.
  initialLogEnv <- initLogEnv "basket-mini" "production"

  -- 3. Register the stdout scribe. We can use defaultScribeSettings.
  let logEnvWithStdout = registerScribe "stdout" handleScribe defaultScribeSettings initialLogEnv

  -- 4. Use 'bracket' to ensure scribes are closed properly.
  bracket logEnvWithStdout closeScribes action


-- | A helper that waits for any of a list of named async tasks to finish.
--   It correctly captures both successful results and exceptions.
waitAnyNamed :: [(String, Async a)] -> IO (String, Either SomeException a)
waitAnyNamed namedAsyncs = do
  -- Use waitAnyCatch, which is designed for this exact purpose.
  -- Its signature is: [Async a] -> IO (Async a, Either SomeException a)
  (finishedAsync, eitherResult) <- waitAnyCatch (map snd namedAsyncs)
  -- Find the name associated with the finished async handle
  case find (\(_, a) -> asyncThreadId a == asyncThreadId finishedAsync) namedAsyncs of
    Just (name, _) ->
      -- Return the found name and the 'Either' result directly.
      pure (name, eitherResult)
    Nothing ->
      -- This fallback should ideally never be reached.
      pure ("<unknown>", eitherResult)


main :: IO ()
main = do
  -- Step 1: Create a new TLS-enabled manager using our custom settings.
  -- This is where the magic from 'http-client-tls' happens.
  tlsManager <- newManager tlsManagerSettings
  withLogEnv tlsManager $ \logEnv -> do
    -- 2. Load configuration from environment variables
    cfg@GlobalCfg.Config {..} <- GlobalCfg.loadConfig

    -- 3. Define the connection string.
    let connString = string configDBConnString
        
    -- 4. Build the configuration using the DSL.
    let poolConfig = Config.settings
         [ Config.size 10                         -- Pool size of 10
         , Config.acquisitionTimeout 10           -- Timeout of 10 seconds
         , Config.staticConnectionSettings [connection connString] -- The connection string itself
         ]

    -- 5. Acquire the pool using the generated config.
    pool <- Pool.acquire poolConfig

    -- 7. Create the shared AppState
    let appConfig = Config
         { _appDBPool               = pool
         , _appLogEnv               = logEnv 
         , _configHttpManager       = tlsManager
         , _configTelegramBotToken  = configTelegramBotToken 
         , _configTelegramChannelId = configTelegramChannelId
         , _configSideCarUrl        = configSideCarUrl
         , _configStorageRoot       = configStorageRoot
         }

    let state = State 0
    initialState <- newTVarIO state
  
    -- Define our concurrent tasks as a list of IO actions.
    -- Task 1: The Web Server
    let server = 
          hoistServerWithContext
          basketMiniApiProxy
          (Proxy :: Proxy '[])
          (appToHandler appConfig initialState) 
          (toServant apiHandlers)
    let runWarpApp = 
          run configApiPort $ 
            methodsCors $ 
              serveWithContext 
                basketMiniApiProxy EmptyContext server

    -- Create the runner function that bridges AppM and IO.
    let appMToHandler :: forall a. AppM a -> IO (Either ServerError a)
        appMToHandler = runAppM appConfig initialState

    let connInfo = configConnInfo
    let tasks :: [(Workers, IO ())]
        tasks = [(WebServer, runWarpApp)]

    putStrLn "Spawning concurrent workers..."
    asyncs <- mapM (\(name, action) -> (show name,) <$> async action) $ tasks
    putStrLn "All workers started. Waiting for any worker to exit."

    -- Supervise the tasks. 'waitAny' will block and re-throw any exception.
    (taskName, _) <- waitAnyNamed asyncs
    
    -- Gracefully cancel all other workers on exit.
    -- 1. Trigger cancellations (You already have this)
    --    SIGNAL everyone to die (NON-BLOCKING)
    for_ asyncs $ \(name, a) ->
      when (name /= taskName) $ do
        putStrLn $ "📣 Sending stop signal to: " <> name
        -- 'throwTo' sends the exception and moves on immediately
        liftIO $ throwTo (asyncThreadId a) AsyncCancelled

    -- 2. Wait with a GLOBAL timeout for all of them
    putStrLn "⏳ Waiting for workers to clean up (max 5s)..."
    res <- liftIO $ timeout 5000000 $ mapM_ (void . waitCatch . snd) asyncs
              
    case res of
      Nothing -> putStrLn "⚠️ Some workers failed to exit in time. Forcing shutdown."
      Just _  -> putStrLn "✅ All workers terminated gracefully."

    appMToHandler $ do
      $(logTM) AlertS $ logStr $ "Worker '" <> T.pack taskName <> "' finished. Initiating shutdown sequence."
      let msg = "Worker '" <> T.pack taskName <> "' finished unexpectedly. System has been shut down."
      -- Perform any additional cleanup if necessary (e.g., close DB connections, flush logs)
      liftIO $ threadDelay 1000000 -- Give some time for logs to flush 

    throwIO $ userError $ "Worker '" <> taskName <> "' finished unexpectedly. System has been shut down."