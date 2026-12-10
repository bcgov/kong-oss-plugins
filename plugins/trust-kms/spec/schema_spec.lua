local Schema = require "kong.db.schema"
local definition = assert(loadfile("src/schema.lua"))()
local schema = assert(Schema.new(definition))

local function validate(overrides)
  local config = {
    backend = "local",
    operation = "sign",
    direction = "request",
    keyset_name = "sdx.org.example.dev",
    private_key_location = "/tmp/signing.pem",
    signature_header_key = "X-Edge-Token",
  }
  for key, value in pairs(overrides or {}) do
    config[key] = value
  end
  local entity = schema:process_auto_fields({ protocols = { "http" }, config = config }, "insert")
  return schema:validate(entity)
end

describe("trust-kms configuration schema", function()
  it("accepts local and AWS signing configurations with registered-key lookup", function()
    assert.is_truthy(validate())
    assert.is_truthy(validate({ backend = "aws", aws_alias = "alias/entity-signing" }))
    assert.is_truthy(validate({
      backend = "aws",
      aws_alias = "arn:aws:kms:ca-central-1:123456789012:alias/entity-signing",
    }))
  end)

  it("requires keyset_name for every signing backend", function()
    for _, backend in ipairs({ "local", "aws" }) do
      local ok, err = validate({
        backend = backend,
        aws_alias = backend == "aws" and "alias/entity-signing" or nil,
        keyset_name = ngx.null,
      })
      assert.is_falsy(ok, backend .. " signing without keyset_name was accepted")
      assert.matches("keyset_name is required", require("cjson").encode(err))
    end
  end)

  it("requires an alias for AWS signing and rejects key IDs", function()
    local ok, err = validate({ backend = "aws", aws_alias = ngx.null })
    assert.is_falsy(ok)
    assert.matches("aws_alias is required", require("cjson").encode(err))

    for _, invalid in ipairs({
      "key-id",
      "arn:aws:kms:ca-central-1:123456789012:key/key-id",
    }) do
      local alias_ok = validate({ backend = "aws", aws_alias = invalid })
      assert.is_falsy(alias_ok, "AWS signing accepted a key ID instead of an alias")
    end
  end)

  it("does not require signing lookup fields for key creation", function()
    assert.is_truthy(validate({ operation = "create_key", keyset_name = ngx.null }))
    assert.is_truthy(validate({
      backend = "aws",
      operation = "create_key",
      keyset_name = ngx.null,
      aws_alias = ngx.null,
    }))
  end)

  it("rejects the removed key_id field", function()
    local ok = validate({
      backend = "aws",
      aws_alias = "alias/entity-signing",
      key_id = "legacy-key-id",
    })
    assert.is_falsy(ok)
  end)
end)
