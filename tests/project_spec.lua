-- The project config, which arrives with a cloned repository.
--
-- `.lvim/remote/config.lua` is user-authored project data, so a clone can carry one. The module
-- treats it as such and the validator is where that is enforced -- which makes it worth stating
-- precisely:
--
--   * `host` reaches argv in positional / option-adjacent slots of ssh, scp and rsync, and ssh has
--     no reliable `--`. A `-`-leading value would be read as an OPTION, and `-oProxyCommand=…` is
--     local command execution. So the shape is restricted at the validation seam;
--   * plaintext secrets are refused outright -- auth is ssh's business;
--   * the chunk runs in an EMPTY environment, so the file cannot call anything at all.
--
-- Every one of those is a refusal, and a refusal only counts if it is measured.

local project = require("lvim-remote.project")
local watch = require("lvim-remote.watch")

--- A valid target, to be spoiled one field at a time.
---@param over? table
---@return table
local function target(over)
    return vim.tbl_extend("force", { host = "myalias", path = "/srv/app" }, over or {})
end

--- Validate a config and report whether it passed plus the messages.
---@param cfg any
---@return boolean ok
---@return string[] errs
local function validate(cfg)
    return project.validate(cfg)
end

--- A project root holding `source` as its remote config.
---@param source string
---@return string root
---@return string path
local function project_with(source)
    local root = vim.fn.tempname()
    vim.fn.mkdir(root .. "/.lvim/remote", "p")
    local path = root .. "/.lvim/remote/config.lua"
    vim.fn.writefile(vim.split(source, "\n", { plain = true }), path)
    project.invalidate()
    return root, path
end

describe("lvim-remote: validating a project config")

it("a valid config passes", function()
    local ok, errs = validate({ targets = { prod = target() } })
    eq(true, ok, vim.inspect(errs))
    eq({}, errs)
end)

it("a config that is not a table of targets is refused", function()
    eq(false, (validate("not a table")))
    eq(false, (validate({})), "no targets is nothing to deploy to")
    eq(false, (validate({ targets = {} })))
    eq(false, (validate({ targets = { prod = "not a table" } })))
end)

it("a host that would be read as an option is refused", function()
    -- The documented attack: ssh has no reliable end-of-options, so a leading dash makes the
    -- value an option, and -oProxyCommand= runs a local command.
    local ok, errs = validate({ targets = { prod = target({ host = "-oProxyCommand=touch /tmp/pwned" }) } })
    eq(false, ok)
    truthy(table.concat(errs, " "):match("host"), vim.inspect(errs))

    eq(false, (validate({ targets = { prod = target({ host = "-v" }) } })))
end)

it("a host carrying whitespace, a slash or a quote is refused", function()
    for _, host in ipairs({ "my alias", "a/b", "a'b", 'a"b', "a;b", "a&b", "a$b", "" }) do
        eq(false, (validate({ targets = { prod = target({ host = host }) } })), ("host %q was accepted"):format(host))
    end
end)

it("an ssh alias and a user@host are both accepted", function()
    for _, host in ipairs({ "myalias", "my_alias", "user@example.com", "user@192.168.0.3", "a-b.c" }) do
        eq(true, (validate({ targets = { prod = target({ host = host }) } })), ("host %q was refused"):format(host))
    end
end)

it("a remote path has to be absolute", function()
    eq(false, (validate({ targets = { prod = target({ path = "relative/path" }) } })))
    eq(false, (validate({ targets = { prod = target({ path = "" }) } })))
    eq(true, (validate({ targets = { prod = target({ path = "/" }) } })))
end)

it("a plaintext secret refuses the whole config", function()
    for _, key in ipairs({ "password", "passwd", "pass", "sshpass", "secret", "token" }) do
        local ok, errs = validate({ targets = { prod = target({ [key] = "hunter2" }) } })
        eq(false, ok, key .. " was accepted")
        truthy(table.concat(errs, " "):match("plaintext secrets"), vim.inspect(errs))
    end
end)

it("a boolean flag that happens to share a secret's name is not a secret", function()
    -- The rule is about an actual credential: a string value. A flag is not one.
    eq(true, (validate({ targets = { prod = target({ pass = true }) } })))
end)

it("a port must be a whole number in range", function()
    eq(true, (validate({ targets = { prod = target({ port = 2222 }) } })))
    eq(true, (validate({ targets = { prod = target() } })), "no port at all leaves it to ssh_config")
    for _, port in ipairs({ 0, -1, 65536, 22.5 }) do
        eq(false, (validate({ targets = { prod = target({ port = port }) } })), ("port %s was accepted"):format(port))
    end
    eq(false, (validate({ targets = { prod = target({ port = "22" }) } })), "a string is not a port")
end)

it("excluded must be a list of strings", function()
    eq(true, (validate({ targets = { prod = target({ excluded = { ".git", "*.log" } }) } })))
    eq(true, (validate({ targets = { prod = target({ excluded = {} }) } })))
    eq(false, (validate({ targets = { prod = target({ excluded = "*.log" }) } })))
    eq(false, (validate({ targets = { prod = target({ excluded = { 42 } }) } })))
end)

it("a default has to name a target that exists", function()
    eq(true, (validate({ targets = { prod = target() }, default = "prod" })))
    eq(false, (validate({ targets = { prod = target() }, default = "staging" })))
end)

it("upload_on_save is a boolean", function()
    eq(true, (validate({ targets = { prod = target() }, upload_on_save = true })))
    eq(false, (validate({ targets = { prod = target() }, upload_on_save = "yes" })))
end)

it("every problem is reported, not just the first", function()
    local ok, errs = validate({
        targets = { prod = target({ host = "-v", path = "relative", port = 0, password = "x" }) },
        default = "missing",
        upload_on_save = "yes",
    })
    eq(false, ok)
    truthy(#errs >= 5, "a config with six problems should not report one: " .. vim.inspect(errs))
end)

describe("lvim-remote: loading it from disk")

it("a config file that returns a table loads", function()
    local root = project_with('return { targets = { prod = { host = "alias", path = "/srv" } } }')
    local cfg, err = project.load(root)
    truthy(cfg, tostring(err))
    eq("alias", cfg.targets.prod.host)
end)

it("a config file that calls a function cannot run it", function()
    -- The empty environment is the point: a cloned repo's config is data, not code.
    local root = project_with('return { targets = { prod = { host = os.getenv("HOME"), path = "/srv" } } }')
    local cfg, err = project.load(root)
    eq(nil, cfg, "a config that executed would be a cloned repo running code")
    truthy(err and err:match("error evaluating"), tostring(err))
end)

it("a config file that does not parse is refused with a message", function()
    local root = project_with("return { this is not lua")
    local cfg, err = project.load(root)
    eq(nil, cfg)
    truthy(err and err:match("cannot parse"), tostring(err))
end)

it("an invalid config is refused at load, with its reasons", function()
    local root = project_with('return { targets = { prod = { host = "-v", path = "x" } } }')
    local cfg, err = project.load(root)
    eq(nil, cfg)
    truthy(err and err:match("invalid"), tostring(err))
    truthy(err:match("host"), tostring(err))
end)

it("a project with no config says which file it looked for", function()
    local root = vim.fn.tempname()
    vim.fn.mkdir(root, "p")
    local cfg, err = project.load(root)
    eq(nil, cfg)
    truthy(err and err:match("no project config"), tostring(err))
    truthy(err:match("config%.lua"), tostring(err))
end)

it("an unchanged file is answered from the cache", function()
    local root = project_with('return { targets = { prod = { host = "alias", path = "/srv" } } }')
    local first = project.load(root)
    local second = project.load(root)
    truthy(rawequal(first, second), "the same table, i.e. the file was not re-read")
end)

it("an edited file is re-read without a reload step", function()
    local root, path = project_with('return { targets = { prod = { host = "alias", path = "/srv" } } }')
    eq("alias", project.load(root).targets.prod.host)

    -- A different SIZE, so this is caught even within the same second -- which is the reason the
    -- cache key is mtime plus size rather than the second alone.
    vim.fn.writefile({ 'return { targets = { prod = { host = "other-alias", path = "/srv/elsewhere" } } }' }, path)
    eq("other-alias", project.load(root).targets.prod.host, "an edited config must not need a manual reload")
end)

describe("lvim-remote: which saved files are uploaded")

it("a plain entry matches a whole path component at any depth", function()
    eq(true, watch.excluded(".git", { ".git" }))
    eq(true, watch.excluded(".git/config", { ".git" }))
    eq(true, watch.excluded("deep/nested/.git/x", { ".git" }))
    eq(false, watch.excluded("gitignore", { ".git" }), "a component, not a substring")
    eq(false, watch.excluded("src/mygit/x", { ".git" }))
end)

it("a plain entry also matches a leading path prefix", function()
    eq(true, watch.excluded("dist/assets/app.js", { "dist/assets" }))
    eq(false, watch.excluded("src/dist2/x", { "dist/assets" }))
end)

it("a trailing slash on a pattern makes no difference", function()
    eq(true, watch.excluded("node_modules/pkg/index.js", { "node_modules/" }))
end)

it("a wildcard without a slash matches a basename at any depth", function()
    eq(true, watch.excluded("app.log", { "*.log" }))
    eq(true, watch.excluded("var/logs/app.log", { "*.log" }), "the same rsync anchoring rule")
    eq(false, watch.excluded("app.logs", { "*.log" }))
end)

it("a wildcard with a slash is anchored to the project root", function()
    eq(true, watch.excluded("build/app.js", { "build/*.js" }))
    eq(false, watch.excluded("src/build/app.js", { "build/*.js" }), "anchored, so a nested build is not caught")
end)

it("nothing is excluded when nothing is listed", function()
    eq(false, watch.excluded("anything/at/all.txt", {}))
    eq(false, watch.excluded("anything/at/all.txt", nil))
end)

it("one pattern of several is enough", function()
    eq(true, watch.excluded("app.log", { ".git", "node_modules", "*.log" }))
end)
