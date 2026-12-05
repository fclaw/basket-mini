{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE TemplateHaskell #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE RankNTypes #-}
{-# LANGUAGE ScopedTypeVariables #-}

module Concurrency (pooledForConcurrentlyN) where

import Control.Concurrent.Async.Lifted (mapConcurrently)
import Control.Monad (forM)
import Control.Monad.Trans.Control (MonadBaseControl)
import Control.Monad.IO.Class (MonadIO)



-- | Helper to split list into chunks of N
chunkList :: Int -> [a] -> [[a]]
chunkList _ [] = []
chunkList n xs =
  let (chunk, rest) = splitAt n xs
  in chunk : chunkList n rest

-- | maps an action over a list using at most N concurrent threads.
-- Valid types: IO, ReaderT config IO, AppM, etc.
pooledForConcurrentlyN 
  :: (MonadBaseControl IO m, MonadIO m)
  => Int          -- ^ Max threads
  -> [a]          -- ^ Input list
  -> (a -> m b)   -- ^ Action to apply
  -> m [b]        -- ^ Ordered list of results
pooledForConcurrentlyN n _ _ | n <= 0 = error "pooledForConcurrentlyN: thread limit must be > 0"
pooledForConcurrentlyN n xs action = do
    -- 1. Split input into batches
    let batches = chunkList n xs
    -- 2. Run batches Sequentially (Monadic bind)
    --    Inside each batch, run Concurrently (Async)
    resultsOfBatches <- forM batches $ mapConcurrently action
    -- 3. Flatten the results
    return (concat resultsOfBatches)
