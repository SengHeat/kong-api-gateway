-- gateway-identity: forwards the verified caller (sub / sid / azp) to the services with the gateway's shared key.
local typedefs = require "kong.db.schema.typedefs"

return {
  name = "gateway-identity",
  fields = {
    { protocols = typedefs.protocols_http },
    { config = {
        type = "record",
        fields = {
          -- Same value as GATEWAY_SHARED_KEY in every service's .env.
          { shared_key = { type = "string", required = true, len_min = 16, referenceable = true } },
        },
    } },
  },
}
