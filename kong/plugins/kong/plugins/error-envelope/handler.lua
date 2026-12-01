-- error-envelope
--
-- Kong answers some requests itself (jwt → 401, rate-limiting → 429, no route → 404, upstream down → 502…)
-- with its own body: {"message":"Unauthorized"}. This plugin rewrites those responses into the envelope
-- used by every ERP service (template HttpExceptionFilter):
--
--   {"success":false,"statusCode":401,"message":"Access token is missing",
--    "error":{"code":"TOKEN_INVALID"},"path":"/api/v1/users","timestamp":"2026-11-18T03:29:53.675Z"}
--
-- Responses that come from an upstream service (kong.response.get_source() == "service") are never touched.
local cjson = require "cjson.safe"

local ErrorEnvelope = {
  -- Response phases run in ascending priority order → a very low priority makes this the last plugin
  -- to see the response, after anything else changed it.
  PRIORITY = -1000,
  VERSION = "1.0.0",
}

-- Same codes as the services' HTTP_STATUS_TO_CODE (src/common/errors/app-error.ts), plus gateway-only ones.
local CODES = {
  [400] = "VALIDATION_FAILED",
  [401] = "UNAUTHENTICATED",
  [403] = "FORBIDDEN",
  [404] = "NOT_FOUND",
  [405] = "METHOD_NOT_ALLOWED",
  [409] = "CONFLICT",
  [413] = "PAYLOAD_TOO_LARGE",
  [414] = "URI_TOO_LONG",
  [422] = "UNPROCESSABLE",
  [429] = "RATE_LIMITED",
  [431] = "HEADERS_TOO_LARGE",
  [502] = "SERVICE_UNAVAILABLE",
  [503] = "SERVICE_UNAVAILABLE",
  [504] = "GATEWAY_TIMEOUT",
}

local DEFAULT_MESSAGES = {
  [404] = "Route not found",
  [413] = "Request payload is too large",
  [429] = "Too many requests",
  [502] = "Service is unavailable",
  [503] = "Service is unavailable",
  [504] = "Service did not respond in time",
}

--- 401s from the jwt plugin → the exact codes/messages of the services' AuthenticationGuard.
local function token_error(message)
  local m = (message or ""):lower()
  if m:find("expired", 1, true) then
    return "TOKEN_EXPIRED", "Access token has expired"
  end
  if m == "" or m == "unauthorized" then
    return "TOKEN_INVALID", "Access token is missing"
  end
  return "TOKEN_INVALID", "Access token is invalid"
end

local function original_message(raw)
  if not raw or raw == "" then return nil end
  local decoded = cjson.decode(raw)
  if type(decoded) == "table" and type(decoded.message) == "string" then
    return decoded.message
  end
  -- Plain-text / HTML error pages: keep a short, single-line text.
  local text = raw:gsub("<[^>]+>", " "):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
  return text ~= "" and text:sub(1, 200) or nil
end

local function iso_timestamp()
  local now = ngx.now()
  local seconds = math.floor(now)
  return os.date("!%Y-%m-%dT%H:%M:%S", seconds) .. string.format(".%03dZ", math.floor((now - seconds) * 1000))
end

local function build_body(status, raw)
  local message = original_message(raw)
  local code
  if status == 401 then
    code, message = token_error(message)
  else
    code = CODES[status] or (status >= 500 and "INTERNAL_ERROR" or "BAD_REQUEST")
    if status >= 500 or not message then
      -- Never leak upstream / nginx internals on 5xx.
      message = DEFAULT_MESSAGES[status] or message or "Internal server error"
    elseif status == 404 and message:lower():find("no route", 1, true) then
      message = DEFAULT_MESSAGES[404]
    end
  end

  -- Built by hand to keep the services' field order (cjson does not preserve key order).
  return table.concat({
    '{"success":false',
    ',"statusCode":', tostring(status),
    ',"message":', cjson.encode(message),
    ',"error":{"code":', cjson.encode(code), '}',
    ',"path":', cjson.encode(ngx.var.request_uri or kong.request.get_path()),
    ',"timestamp":', cjson.encode(iso_timestamp()),
    '}',
  })
end

function ErrorEnvelope:header_filter(_conf)
  local status = kong.response.get_status()
  if status < 400 or kong.response.get_source() == "service" then return end

  kong.ctx.plugin.wrap = true
  kong.ctx.plugin.status = status
  kong.ctx.plugin.chunks = {}
  kong.response.clear_header("Content-Length")
  kong.response.set_header("Content-Type", "application/json; charset=utf-8")
end

function ErrorEnvelope:body_filter(_conf)
  local ctx = kong.ctx.plugin
  if not ctx.wrap then return end

  local chunk, eof = ngx.arg[1], ngx.arg[2]
  if chunk and chunk ~= "" then ctx.chunks[#ctx.chunks + 1] = chunk end

  if eof then
    ngx.arg[1] = build_body(ctx.status, table.concat(ctx.chunks))
  else
    ngx.arg[1] = nil
  end
end

return ErrorEnvelope
