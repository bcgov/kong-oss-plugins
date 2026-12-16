local real_kong
local real_ngx
local real_getenv
local replaced = {}

local function replace_module(name, value)
  replaced[name] = package.loaded[name]
  package.loaded[name] = value
end

local function load_signature_base(get_pubkey, public_key_location)
  replace_module("pl.file", {
    read = function()
      return "certificate"
    end,
  })
  replace_module("resty.openssl.x509", {
    new = function()
      return { get_pubkey = get_pubkey }
    end,
  })
  replace_module("resty.openssl.digest", {
    new = function()
      return { update = function() return true end }
    end,
  })
  replace_module("resty.openssl.pkey", {})

  os.getenv = function(name)
    if name == "KONG_SIGNING_CERT" then return public_key_location end
    return real_getenv(name)
  end
  local signature_base = assert(loadfile("src/signature_base.lua"))()
  os.getenv = real_getenv
  return signature_base
end

describe("trust-sign public key verification", function()
  before_each(function()
    real_kong = _G.kong
    real_ngx = _G.ngx
    real_getenv = os.getenv
    replaced = {}
    _G.ngx = { ERR = "error", log = function() end }
    _G.kong = {
      cache = {
        get = function(_, _, _, loader, location)
          return loader(location)
        end,
      },
      log = { warn = function() end, err = function() end },
    }
  end)

  after_each(function()
    for name, value in pairs(replaced) do
      package.loaded[name] = value
    end
    _G.kong = real_kong
    _G.ngx = real_ngx
    os.getenv = real_getenv
  end)

  it("uses KONG_SIGNING_CERT and a stable fallback when its certificate has no public key", function()
    local signature_base = load_signature_base(function()
      return nil
    end, "/mounted/signing.crt")

    local verified, err = signature_base.verify(
      {},
      "signature",
      "input",
      "sha256"
    )

    assert.is_nil(verified)
    assert.equal(
      "Failed to create public key object: certificate has no public key",
      err
    )
  end)

  it("preserves an error returned while extracting the public key", function()
    local signature_base = load_signature_base(function()
      return nil, "invalid public key"
    end)

    local verified, err = signature_base.verify(
      { public_key_location = "/mounted/signing.crt" },
      "signature",
      "input",
      "sha256"
    )

    assert.is_nil(verified)
    assert.equal("Failed to create public key object: invalid public key", err)
  end)
end)
