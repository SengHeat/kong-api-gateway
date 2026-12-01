-- gateway-identity
--
-- Tells the services who is calling — they never see or verify the Keycloak token themselves (@erp/auth-client v2):
--
--   1. removes x-gateway-key / x-user-sub / x-session-id / x-client-id sent by the client (no spoofing);
--   2. adds x-gateway-key: <GATEWAY_SHARED_KEY> to every proxied request (the services refuse requests without it);
--   3. on routes where the jwt plugin verified the token, adds x-user-sub (sub), x-session-id (sid) and
--      x-client-id (azp) from its claims. Public routes (login, refresh…) get only the gateway key.
--
-- Runs after jwt (PRIORITY 1450): only a token jwt has verified is read (kong.ctx.shared.authenticated_jwt_token).
local jwt_parser = require "kong.plugins.jwt.jwt_parser"

local GatewayIdentity = {
  PRIORITY = 1000,
  VERSION = "1.0.0",
}

local IDENTITY_HEADERS = { "x-gateway-key", "x-user-sub", "x-session-id", "x-client-id" }

local function set_claim(header, value)
  if type(value) == "string" and value ~= "" then
    kong.service.request.set_header(header, value)
  end
end

function GatewayIdentity:access(conf)
  for _, header in ipairs(IDENTITY_HEADERS) do
    kong.service.request.clear_header(header)
  end
  kong.service.request.set_header("x-gateway-key", conf.shared_key)

  local token = kong.ctx.shared.authenticated_jwt_token
  if not token then
    return
  end
  local jwt, err = jwt_parser:new(token)
  if not jwt then
    -- jwt already verified this token, so this should not happen; send no identity → the service answers 401.
    kong.log.err("gateway-identity: cannot decode the verified token: ", err)
    return
  end
  set_claim("x-user-sub", jwt.claims.sub)
  set_claim("x-session-id", jwt.claims.sid)
  set_claim("x-client-id", jwt.claims.azp)
end

return GatewayIdentity
