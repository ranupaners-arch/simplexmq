{-# LANGUAGE LambdaCase #-}
{-# LANGUAGE NamedFieldPuns #-}
{-# LANGUAGE OverloadedStrings #-}

-- | bubuLand: Firebase Cloud Messaging (HTTP v1) push provider for Android devices.
--
-- The push only wakes the app: message pushes carry no message data at all, and the verification
-- push carries the registration code encrypted with the token DH secret, as for APNS.
-- Credentials are a Google service account JSON file, its path is set in FCM_SERVICE_ACCOUNT_FILE.
module Simplex.Messaging.Notifications.Server.Push.FCM
  ( FCMPushClientConfig (..),
    FCMPushClient,
    defaultFCMPushClientConfig,
    createFCMPushClient,
    fcmPushProviderClient,
  ) where

import Control.Exception (SomeException, throwIO, try)
import Control.Logger.Simple
import Control.Monad.Trans.Except (ExceptT (..))
import Crypto.Hash.Algorithms (SHA256 (..))
import qualified Crypto.PubKey.RSA as RSA
import qualified Crypto.PubKey.RSA.PKCS15 as RSA
import Crypto.Random (ChaChaDRG)
import qualified Crypto.Store.PKCS8 as PK
import Data.Aeson ((.:), (.:?), (.=))
import qualified Data.Aeson as J
import qualified Data.Aeson.Key as JK
import qualified Data.Aeson.Types as JT
import qualified Data.ByteString.Base64.URL as U
import Data.ByteString.Char8 (ByteString)
import qualified Data.ByteString.Lazy as LB
import Data.Functor (($>))
import Data.Int (Int64)
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Text (Text)
import qualified Data.Text as T
import Data.Text.Encoding (decodeLatin1, encodeUtf8)
import Data.Time.Clock.System (getSystemTime, systemSeconds)
import qualified Data.X509 as X
import qualified Network.HTTP.Client as HC
import Network.HTTP.Client.TLS (tlsManagerSettings)
import qualified Network.HTTP.Types as N
import qualified Simplex.Messaging.Crypto as C
import Simplex.Messaging.Encoding.String (strEncode)
import Simplex.Messaging.Notifications.Protocol
import Simplex.Messaging.Notifications.Server.Push.APNS (PushNotification (..), PushProviderClient, PushProviderError (..))
import Simplex.Messaging.Notifications.Server.Store.Types (NtfTknRec (..))
import Simplex.Messaging.Util (tshow)
import System.Environment (getEnv)
import UnliftIO.STM

data FCMPushClientConfig = FCMPushClientConfig
  { serviceAccountFileEnv :: String,
    fcmPaddedNtfLength :: Int,
    -- | seconds before expiry when the cached OAuth access token is refreshed
    accessTokenMargin :: Int64
  }

defaultFCMPushClientConfig :: FCMPushClientConfig
defaultFCMPushClientConfig =
  FCMPushClientConfig
    { serviceAccountFileEnv = "FCM_SERVICE_ACCOUNT_FILE",
      fcmPaddedNtfLength = 512,
      accessTokenMargin = 300
    }

data ServiceAccount = ServiceAccount
  { saProjectId :: Text,
    saClientEmail :: Text,
    saPrivateKey :: RSA.PrivateKey,
    saTokenUri :: String
  }

data FCMPushClient = FCMPushClient
  { serviceAccount :: ServiceAccount,
    manager :: HC.Manager,
    accessToken :: TVar (Maybe (ByteString, Int64)),
    nonceDrg :: TVar ChaChaDRG,
    fcmCfg :: FCMPushClientConfig
  }

createFCMPushClient :: FCMPushClientConfig -> IO FCMPushClient
createFCMPushClient fcmCfg@FCMPushClientConfig {serviceAccountFileEnv} = do
  serviceAccount <- getEnv serviceAccountFileEnv >>= readServiceAccount
  manager <- HC.newManager tlsManagerSettings
  accessToken <- newTVarIO Nothing
  nonceDrg <- C.newRandom
  logInfo $ "FCM push client for project " <> saProjectId serviceAccount
  pure FCMPushClient {serviceAccount, manager, accessToken, nonceDrg, fcmCfg}

readServiceAccount :: FilePath -> IO ServiceAccount
readServiceAccount path =
  J.eitherDecodeFileStrict path >>= either err (either err pure . JT.parseEither parseServiceAccount)
  where
    err = throwIO . userError . ("FCM service account: " <>)
    parseServiceAccount :: J.Value -> JT.Parser ServiceAccount
    parseServiceAccount = J.withObject "ServiceAccount" $ \o -> do
      saProjectId <- o .: "project_id"
      saClientEmail <- o .: "client_email"
      saTokenUri <- o .: "token_uri"
      pem <- o .: "private_key"
      case PK.readKeyFileFromMemory (encodeUtf8 pem) of
        [PK.Unprotected (X.PrivKeyRSA saPrivateKey)] -> pure ServiceAccount {saProjectId, saClientEmail, saPrivateKey, saTokenUri}
        _ -> fail "private_key is not an unencrypted RSA PKCS8 key"

fcmScope :: Text
fcmScope = "https://www.googleapis.com/auth/firebase.messaging"

-- | OAuth2 access token for the service account (JWT bearer grant), cached until shortly before expiry.
getAccessToken :: FCMPushClient -> IO ByteString
getAccessToken FCMPushClient {serviceAccount = sa, manager, accessToken, fcmCfg = FCMPushClientConfig {accessTokenMargin}} = do
  now <- systemSeconds <$> getSystemTime
  readTVarIO accessToken >>= \case
    Just (tkn, expiresAt) | now < expiresAt - accessTokenMargin -> pure tkn
    _ -> do
      jwt <- signedJWT sa now
      req <- HC.urlEncodedBody [("grant_type", "urn:ietf:params:oauth:grant-type:jwt-bearer"), ("assertion", jwt)] <$> HC.parseRequest (saTokenUri sa)
      resp <- HC.httpLbs req manager
      case J.eitherDecode (HC.responseBody resp) >>= JT.parseEither parseTokenResponse of
        Right (tkn, ttl) -> do
          atomically $ writeTVar accessToken $ Just (tkn, now + ttl)
          pure tkn
        Left e -> throwIO $ userError $ "FCM access token error " <> show (N.statusCode $ HC.responseStatus resp) <> ": " <> e
  where
    parseTokenResponse :: J.Value -> JT.Parser (ByteString, Int64)
    parseTokenResponse = J.withObject "TokenResponse" $ \o -> (,) <$> (encodeUtf8 <$> o .: "access_token") <*> o .: "expires_in"

signedJWT :: ServiceAccount -> Int64 -> IO ByteString
signedJWT ServiceAccount {saClientEmail, saPrivateKey, saTokenUri} now =
  RSA.signSafer (Just SHA256) saPrivateKey input >>= \case
    Right sig -> pure $ input <> "." <> U.encodeUnpadded sig
    Left e -> throwIO $ userError $ "FCM JWT signing error: " <> show e
  where
    input = jwtEncode header <> "." <> jwtEncode claims
    header = J.object ["alg" .= ("RS256" :: Text), "typ" .= ("JWT" :: Text)]
    claims = J.object ["iss" .= saClientEmail, "scope" .= fcmScope, "aud" .= saTokenUri, "iat" .= now, "exp" .= (now + 3600)]
    jwtEncode :: J.Value -> ByteString
    jwtEncode = U.encodeUnpadded . LB.toStrict . J.encode

fcmPushProviderClient :: FCMPushClient -> PushProviderClient
fcmPushProviderClient c tkn pn =
  ExceptT $ either connectionError id <$> (try (fcmDeliver c tkn pn) :: IO (Either SomeException (Either PushProviderError ())))
  where
    connectionError e = Left $ PPRetryLater $ "FCM: " <> tshow e

fcmDeliver :: FCMPushClient -> NtfTknRec -> PushNotification -> IO (Either PushProviderError ())
fcmDeliver c@FCMPushClient {serviceAccount = sa, manager, accessToken, nonceDrg, fcmCfg} NtfTknRec {token = DeviceToken _ tknStr, tknDhSecret} pn = do
  nonce <- atomically $ C.randomCbNonce nonceDrg
  case fcmData nonce of
    Left e -> pure $ Left $ PPCryptoError e
    Right ntfData -> do
      authToken <- getAccessToken c
      req0 <- HC.parseRequest $ "https://fcm.googleapis.com/v1/projects/" <> T.unpack (saProjectId sa) <> "/messages:send"
      let android = J.object ["priority" .= ("HIGH" :: Text), "ttl" .= ("86400s" :: Text)]
          message = J.object ["token" .= decodeLatin1 tknStr, "android" .= android, "data" .= J.object [k .= v | (k, v) <- ntfData]]
          req =
            req0
              { HC.method = N.methodPost,
                HC.requestHeaders = [(N.hAuthorization, "Bearer " <> authToken), (N.hContentType, "application/json")],
                HC.requestBody = HC.RequestBodyLBS $ J.encode $ J.object ["message" .= message]
              }
      resp <- HC.httpLbs req manager
      let status = N.statusCode $ HC.responseStatus resp
          errCode = fcmErrorCode $ HC.responseBody resp
      if status == 200
        then logDebug "FCM response: ok"
        else logWarn $ "FCM error: " <> tshow status <> " " <> errCode
      result status errCode
  where
    -- FCM data values must be strings
    fcmData :: C.CbNonce -> Either C.CryptoError [(JK.Key, Text)]
    fcmData nonce = case pn of
      PNVerification (NtfRegCode code) ->
        (\enc -> [("type", "verification"), ("nonce", decodeLatin1 $ strEncode nonce), ("verification", decodeLatin1 $ U.encode enc)])
          <$> C.cbEncrypt tknDhSecret nonce code (fcmPaddedNtfLength fcmCfg)
      PNMessage _ -> Right [("type", "message")]
      PNCheckMessages -> Right [("type", "checkMessages")]
    result :: Int -> Text -> IO (Either PushProviderError ())
    result status errCode
      | status == 200 = pure $ Right ()
      | errCode == "UNREGISTERED" || status == 404 = pure $ Left $ PPTokenInvalid NTIRUnregistered
      | errCode == "SENDER_ID_MISMATCH" = pure $ Left $ PPTokenInvalid NTIRTokenNotForTopic
      | errCode == "INVALID_ARGUMENT" || status == 400 = pure $ Left $ PPTokenInvalid NTIRBadToken
      | status == 401 || errCode == "THIRD_PARTY_AUTH_ERROR" = atomically (writeTVar accessToken Nothing) $> Left (PPRetryLater "FCM auth")
      | status == 429 || status >= 500 = pure $ Left $ PPRetryLater $ "FCM " <> tshow status
      | otherwise = pure $ Left $ PPResponseError Nothing $ tshow status <> " " <> errCode

-- | errorCode from FCM error details, or the error status
fcmErrorCode :: LB.ByteString -> Text
fcmErrorCode body = either (const "") id $ J.eitherDecode body >>= JT.parseEither parseError
  where
    parseError :: J.Value -> JT.Parser Text
    parseError = J.withObject "FCMResponse" $ \o -> do
      e <- o .: "error"
      st <- e .:? "status"
      ds <- e .:? "details"
      let detailCode = J.withObject "FCMErrorDetail" (.: "errorCode")
          codes = [code | Just code <- map (JT.parseMaybe detailCode) (fromMaybe [] ds)]
      pure $ fromMaybe (fromMaybe "" st) (listToMaybe codes)
