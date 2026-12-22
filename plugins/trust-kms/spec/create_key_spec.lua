local json = require "cjson"
local pkey = require "resty.openssl.pkey"
local csr = require "resty.openssl.x509.csr"

describe("trust-kms organization key creation", function()
  local original_kong, modules, signing_key, kms, original_getenv
  local function replace(name, value)
    modules[name] = { original = package.loaded[name] }
    package.loaded[name] = value
  end

  before_each(function()
    original_kong, modules, kms = _G.kong, {}, {}
    _G.kong = {
      log = { warn = function() end, err = function() end },
      request = { get_raw_body = function()
        return json.encode({
          country = "CA", org_name = "Example", serial_number = "DEV/ORG/RG",
          common_name = "example", san = "example.rg.dev.servers.sdx",
          requester_name = "Test", requester_email = "test@example.com",
        })
      end },
    }
    replace("resty.aws.config", { global = {} })
    replace("resty.aws", function() return { KMS = function() return kms end } end)
    replace("kong.plugins.trust-sign.digest", {})
    replace("kong.plugins.trust-sign.sign", { get_kong_key = function(_, location)
      assert.equal("/mounted/edge.key", location)
      return signing_key:to_PEM("private")
    end })
    replace("kong.plugins.trust-sign.signature_base", {})
    replace("kong.plugins.plugin-log.log", { exit_with_reason = function(_, status, body)
      assert.equal(200, status, body.message)
      return body
    end })
    original_getenv = os.getenv
    os.getenv = function(name)
      if name == "KONG_SIGNING_CERT_KEY" then return "/mounted/edge.key" end
      return original_getenv(name)
    end
    replace("kong.plugins.trust-kms.backends.local", assert(loadfile("src/backends/local.lua"))())
    replace("kong.plugins.trust-kms.backends.aws", assert(loadfile("src/backends/aws.lua"))())
    replace("kong.plugins.trust-kms.csr", assert(loadfile("src/csr.lua"))())
  end)

  after_each(function()
    os.getenv = original_getenv
    _G.kong = original_kong
    for name, saved in pairs(modules) do package.loaded[name] = saved.original end
  end)

  local function issue(backend, curve, bits)
    local handler = assert(loadfile("src/handler.lua"))()
    local response = handler:access({
      operation = "create_key", backend = backend, signature_algorithm = "ECDSA_SHA_512",
    })
    local request = assert(csr.new(response.csr, "PEM"))
    local public = assert(request:get_pubkey())
    assert.is_true(request:verify(public))
    assert.equal("ecdsa-with-SHA" .. bits, request:get_signature_name())
    assert.equal("ECDSA_SHA_" .. bits, response.signing_algorithm)
    assert.equal(signing_key:to_PEM("public"), response.pub_key)
    assert.equal(response.pub_key, public:to_PEM("public"))
    local jwk = json.decode(response.jwk)
    assert.equal(curve, jwk.crv)
    assert.is_nil(jwk.d)
    assert.equal(response.pub_key, assert(pkey.new(response.jwk, {format = "JWK"})):to_PEM("public"))
    return response
  end

  local function mock_aws(wrong_signer)
    function kms:createKey(input)
      assert.equal("ECC_NIST_P384", input.KeySpec)
      assert.equal("SIGN_VERIFY", input.KeyUsage)
      signing_key = assert(pkey.new({type = "EC", curve = "secp384r1"}))
      return {status = 200, body = {KeyMetadata = {KeyId = "org-key"}}}
    end
    function kms:createAlias(input)
      assert.equal("org-key", input.TargetKeyId)
      return {status = 200}
    end
    function kms:getPublicKey(input)
      assert.equal("org-key", input.KeyId)
      return {status = 200, body = {
        KeyId = "arn:aws:kms:ca-central-1:123456789012:key/org-key",
        PublicKey = ngx.encode_base64(signing_key:tostring("public", "DER")),
      }}
    end
    function kms:sign(input)
      assert.equal("org-key", input.KeyId)
      assert.equal("ECDSA_SHA_384", input.SigningAlgorithm)
      local signature = assert((wrong_signer or signing_key):sign(ngx.decode_base64(input.Message), "sha384"))
      return {status = 200, body = {Signature = ngx.encode_base64(signature)}}
    end
  end

  it("creates a P-384 AWS signing key and signs its CSR with SHA-384", function()
    mock_aws()
    local first = issue("aws", "P-384", "384")
    assert.equal("org-key", first.key_id)
    assert.are_not.equal(first.pub_key, issue("aws", "P-384", "384").pub_key)
  end)

  it("rejects an AWS CSR signed by another key", function()
    mock_aws(assert(pkey.new({type = "EC", curve = "secp384r1"})))
    package.loaded["kong.plugins.plugin-log.log"].exit_with_reason = function(_, status, body)
      return status, body
    end
    local handler = assert(loadfile("src/handler.lua"))()
    local status, body = handler:access({operation = "create_key", backend = "aws"})
    assert.equal(500, status)
    assert.equal("Failed to verify organization CSR", body.message)
  end)

  it("uses the mounted P-384 key for local organization registration", function()
    signing_key = assert(pkey.new({type = "EC", curve = "secp384r1"}))
    issue("local", "P-384", "384")
  end)

  it("keeps existing P-256 registrations usable until rotation", function()
    signing_key = assert(pkey.new({type = "EC", curve = "prime256v1"}))
    issue("local", "P-256", "256")
  end)
end)
