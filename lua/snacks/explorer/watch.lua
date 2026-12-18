local M = {}

local Git = require("snacks.explorer.git")
local Tree = require("snacks.explorer.tree")

M._watches = {} ---@type table<string, uv.uv_fs_event_t>

local uv = vim.uv or vim.loop
local timer = assert(uv.new_timer())

---@param path string
---@param cb? fun(file:string, events: uv.fs_event_start.callback.events)
function M.start(path, cb)
  if M._watches[path] ~= nil then
    return
  end
  local handle = assert(vim.uv.new_fs_event())
  local ok, err = handle:start(path, {}, function(_, file, events)
    if cb then
      -- Handle nil filename (FreeBSD kqueue bug where filename may be unavailable)
      -- In that case, we just pass the path being watched
      cb(file and (path .. "/" .. file) or path, events)
    else
      Tree:refresh(path)
      M.refresh()
    end
  end)
  if not ok then
    Snacks.notify.error("Failed to watch " .. path .. ": " .. err)
    if not handle:is_closing() then
      handle:close()
    end
    return
  end
  M._watches[path] = handle
end

---@param path string
function M.stop(path)
  local handle = M._watches[path]
  if handle then
    if not handle:is_closing() then
      handle:close()
    end
    M._watches[path] = nil
  end
end

-- Stop all watches
function M.abort()
  for path in pairs(M._watches) do
    M.stop(path)
  end
end

-- batch updates and give explorer the time to update before the watcher
function M.refresh()
  timer:start(
    100,
    0,
    vim.schedule_wrap(function()
      local pickers = Snacks.picker.get({ source = "explorer", tab = false })
      for _, picker in ipairs(pickers) do
        if picker and not picker.closed and Tree:is_dirty(picker:cwd(), picker.opts) then
          picker.list:set_target()
          vim.schedule(function()
            if not picker or picker.closed then
              return
            end
            picker:find()
          end)
        end
      end
    end)
  )
end

--- The git directory of the repo at `root`: its `.git` directory,
--- or the one its `.git` file points to (worktrees and submodules)
---@param root string
---@return string?
local function git_dir(root)
  local gitdir = root .. "/.git"
  local stat = uv.fs_stat(gitdir)
  if stat and stat.type == "file" then
    -- Linked worktrees and submodules store the actual Git directory in a gitfile.
    local ok, lines = pcall(vim.fn.readfile, gitdir, "", 1)
    local path = ok and lines[1] and lines[1]:match("^gitdir: (.+)$")
    if path then
      local absolute = path:sub(1, 1) == "/" or (jit.os == "Windows" and path:match("^%a:[/\\]"))
      gitdir = svim.fs.normalize(absolute and path or root .. "/" .. path)
    end
    stat = uv.fs_stat(gitdir)
  end
  return stat and stat.type == "directory" and gitdir or nil
end

--- Git directories of the submodules in `dir` (`<git dir>/modules`), recursively.
--- Module names can contain `/`, so a directory without `HEAD` is searched too.
---@param dir string
---@param ret string[]
local function module_dirs(dir, ret)
  local fd = uv.fs_scandir(dir)
  while fd do
    local name, t = uv.fs_scandir_next(fd)
    if not name then
      break
    end
    if t == "directory" then
      local path = dir .. "/" .. name
      if uv.fs_stat(path .. "/HEAD") then
        ret[#ret + 1] = path
        module_dirs(path .. "/modules", ret)
      else
        module_dirs(path, ret)
      end
    end
  end
end

--- Git directories whose `index` changes affect the status of the repo at `root`
---@param root string
---@return string[]
local function git_dirs(root)
  local ret = {} ---@type string[]
  local dir = git_dir(root)
  if dir then
    ret[1] = dir
    if uv.fs_stat(root .. "/.gitmodules") then
      module_dirs(dir .. "/modules", ret)
    end
  end
  return ret
end

function M.watch()
  -- Track used watches
  local used = {} ---@type table<string, boolean>

  local pickers = Snacks.picker.get({ source = "explorer", tab = false })
  local cwds = {} ---@type table<string, boolean>
  for _, picker in ipairs(pickers) do
    cwds[picker:cwd()] = true
  end

  for cwd in pairs(cwds) do
    -- Watch the git dir of the repo containing the cwd, or of the repos below it,
    -- and of their submodules
    for _, root in ipairs(Git.roots(cwd)) do
      local function refresh()
        Git.refresh(root)
        M.refresh()
      end
      for _, dir in ipairs(git_dirs(root)) do
        used[dir] = true
        M.start(dir, function(file)
          local name = vim.fs.basename(file)
          if file == dir or name == "index" or name == "HEAD" or name == "logs" then
            refresh()
          end
        end)
        -- A commit can update the current ref and reflog without touching the index.
        local logs = dir .. "/logs"
        local log_stat = uv.fs_stat(logs)
        if log_stat and log_stat.type == "directory" then
          used[logs] = true
          M.start(logs, function(file)
            if file == logs or vim.fs.basename(file) == "HEAD" then
              refresh()
            end
          end)
        end
      end
    end

    -- Watch open directories. Runs on every explorer refresh, so don't use `Tree:walk`,
    -- which sorts the children of every directory.
    ---@param node snacks.picker.explorer.Node
    local function watch_open(node)
      if node.dir and node.open then
        used[node.path] = true
        M.start(node.path)
      end
      for _, child in pairs(node.children) do
        if child.dir and child.open then
          watch_open(child)
        end
      end
    end
    watch_open(Tree:find(cwd))
  end

  -- Stop unused watches
  for path in pairs(M._watches) do
    if not used[path] then
      M.stop(path)
    end
  end
end

return M
