local url = require "socket.url"

local function present(value)
  return value ~= nil and value ~= ngx.null
end

local function valid_url(value)
  if type(value) ~= "string" or value == "" or value:find("[%s%z]") then
    return false
  end
  local parsed = url.parse(value)
  return parsed and (parsed.scheme == "https" or parsed.scheme == "http")
    and parsed.host and parsed.host ~= "" and not parsed.userinfo
    and not parsed.fragment
end

local function validate(entries)
  if type(entries) ~= "table" or #entries == 0 then
    return nil, "token_endpoints must contain at least one issuer mapping"
  end
  local seen = {}
  for _, entry in ipairs(entries) do
    if type(entry) ~= "table" or not valid_url(entry.issuer)
      or not valid_url(entry.token_endpoint) then
      return nil, "issuer mappings require valid HTTP(S) URLs without credentials or fragments"
    end
    if seen[entry.issuer] then
      return nil, "duplicate issuer in token_endpoints"
    end
    seen[entry.issuer] = true
  end
  return true
end

local function select_endpoint(conf, verified_token)
  if not present(conf.token_endpoints) then
    -- Preserve the existing single-endpoint contract, including direct plugin use.
    return conf.token_endpoint
  end
  if present(conf.token_endpoint) then
    return nil, "token_endpoint and token_endpoints are mutually exclusive", "configuration"
  end
  local ok, err = validate(conf.token_endpoints)
  if not ok then
    return nil, err, "configuration"
  end
  local claims = type(verified_token) == "table" and verified_token.claims
  local issuer = type(claims) == "table" and claims.iss
  if not valid_url(issuer) then
    return nil, "verified subject token has no valid issuer", "authorization"
  end
  for _, entry in ipairs(conf.token_endpoints) do
    if issuer == entry.issuer then
      return entry.token_endpoint
    end
  end
  return nil, "verified subject token issuer is not mapped", "authorization"
end

return {validate = validate, select_endpoint = select_endpoint}
