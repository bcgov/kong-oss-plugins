local pkey = require "resty.openssl.pkey"
local decode = require("ngx.base64").decode_base64url
local json = require "cjson"

describe("trust-sign manifest tokens", function()
  local original_kong, original_sign
  before_each(function()
    original_kong, original_sign = _G.kong, package.loaded.sign
    package.loaded.sign = nil
  end)

  after_each(function()
    _G.kong, package.loaded.sign = original_kong, original_sign
  end)

  local function sign(key, alg, hash_alg)
    local pem = assert(key:to_PEM("private"))
    _G.kong = { cache = {
      get = function(_, name)
        if name:find("trust_sign_public_kid:", 1, true) then return "active" end
        return pem
      end,
    } }
    return require("sign").sign_jwt({
      keyset_name = "edge", private_key_location = "edge.pem",
      alg = alg, hash_alg = hash_alg,
    }, { message = "test" })
  end

  local function verify(key, alg, digest, size)
    local token = assert(sign(key, alg, digest))
    local header, payload, raw = token:match("^([^.]+)%.([^.]+)%.([^.]+)$")
    local decoded = json.decode(decode(header))
    assert.equal(alg, decoded.alg)
    assert.equal("active", decoded.kid)
    local signature = decode(raw)
    assert.equal(size, #signature)
    local public = assert(pkey.new(key:to_PEM("public")))
    local input = header .. "." .. payload
    local opts = { ecdsa_use_raw = alg:sub(1, 2) == "ES" }
    assert.is_true(public:verify(signature, input, digest, nil, opts))
    assert.is_falsy(public:verify(signature, input .. "x", digest, nil, opts))
  end

  -- [Verifies: trust-sign.jwt-token-format.header-alg-single-source-of-truth.rs384]
  it("signs with RS384 and the configured SHA-384 digest", function()
    verify(assert(pkey.new({ type = "RSA", bits = 2048 })), "RS384", "sha384", 256)
  end)

  -- [Verifies: trust-sign.jwt-token-format.header-alg-single-source-of-truth.es384]
  it("signs with ES384 and the configured SHA-384 digest", function()
    verify(assert(pkey.new({ type = "EC", curve = "secp384r1" })), "ES384", "sha384", 96)
  end)

  it("preserves ES256 signing", function()
    verify(assert(pkey.new({ type = "EC", curve = "prime256v1" })), "ES256", "sha256", 64)
  end)
end)
