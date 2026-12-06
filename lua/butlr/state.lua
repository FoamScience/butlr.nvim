local cli = require("butlr.cli")
local config = require("butlr.config")

local M = {}

---@class butlr.HunkInfo
---@field id string
---@field new_start number
---@field new_lines number
---@field old_start number
---@field old_lines number

---@class butlr.FileChange
---@field id string
---@field path string
---@field status string
---@field hunks butlr.HunkInfo[]
---@field branch_name? string
---@field commit_id? string
---@field stack_name? string

---@class butlr.Branch
---@field name string
---@field cli_id string
---@field is_applied boolean
---@field stack_name? string
---@field depth number
---@field commits table[]
---@field changes table[]

---@class butlr.State
---@field unassigned table[]
---@field branches butlr.Branch[]
---@field hunks table<string, butlr.FileChange>
---@field merge_base table?
---@field upstream table?
---@field active_mark? string
---@field conflicted boolean

M.data = {
  unassigned = {},
  branches = {},
  hunks = {},
  merge_base = nil,
  upstream = nil,
  active_mark = nil,
  conflicted = false,
}

local refresh_timer = nil

local function parse_status(status)
  local state = {
    unassigned = status.uncommittedChanges or {},
    branches = {},
    uncommitted_ids = {},
    assigned_branch = {},
    merge_base = status.mergeBase,
    upstream = status.upstreamState,
    conflicted = false,
  }

  for _, change in ipairs(state.unassigned) do
    if change.filePath and change.cliId then
      state.uncommitted_ids[change.filePath] = change.cliId
    end
  end

  for _, stack in ipairs(status.stacks or {}) do
    local root_branch_name = ""
    if stack.branches and #stack.branches > 0 then
      root_branch_name = stack.branches[#stack.branches].name or ""
    end

    for _, change in ipairs(stack.assignedChanges or {}) do
      if change.filePath then
        state.assigned_branch[change.filePath] = root_branch_name
        if change.cliId then
          state.uncommitted_ids[change.filePath] = change.cliId
        end
      end
    end

    local branches = stack.branches or {}
    local num_branches = #branches
    for i = num_branches, 1, -1 do
      local branch = branches[i]
      local depth = num_branches - i + 1
      local b = {
        name = branch.name or "",
        cli_id = branch.cliId or "",
        is_applied = true,
        stack_name = stack.name,
        depth = depth,
        commits = branch.commits or {},
        changes = stack.assignedChanges or {},
      }
      for _, commit in ipairs(b.commits) do
        if commit.conflicted then
          state.conflicted = true
        end
      end
      table.insert(state.branches, b)
    end
  end

  return state
end

local function parse_changed_lines(diff_text, new_start)
  local added = {}
  local removed_at = {}
  local new_line = new_start
  for line in diff_text:gmatch("[^\n]+") do
    if line:sub(1, 2) == "@@" then
      -- skip the hunk header
    elseif line:sub(1, 1) == "+" then
      table.insert(added, new_line)
      new_line = new_line + 1
    elseif line:sub(1, 1) == "-" then
      table.insert(removed_at, new_line)
    else
      new_line = new_line + 1
    end
  end
  return added, removed_at
end

-- Uncommitted diffs emit one entry per hunk with a `<file>:<hunk>` id; committed
-- diffs carry no id. File-level CLI IDs come from `but status -f`, keyed by path.
local function parse_diff(diff_data, fallback_id, id_by_path)
  local hunks = {}
  for _, change in ipairs(diff_data.changes or {}) do
    if change.diff and change.diff.hunks then
      local file_id = (id_by_path and id_by_path[change.path]) or change.id or fallback_id
      local hunk_id = change.id or file_id
      local file_hunks = {}
      for _, h in ipairs(change.diff.hunks) do
        local added, removed_at = parse_changed_lines(h.diff or "", h.newStart)
        table.insert(file_hunks, {
          id = hunk_id,
          new_start = h.newStart,
          new_lines = h.newLines,
          old_start = h.oldStart,
          old_lines = h.oldLines,
          added_lines = added,
          removed_at = removed_at,
        })
      end
      if hunks[change.path] then
        vim.list_extend(hunks[change.path].hunks, file_hunks)
      else
        hunks[change.path] = {
          id = file_id,
          path = change.path,
          status = change.status,
          hunks = file_hunks,
        }
      end
    end
  end
  return hunks
end

local function merge_hunks(target, source, branch_name, commit_id)
  for path, file_change in pairs(source) do
    for _, hunk in ipairs(file_change.hunks) do
      hunk.branch_name = branch_name
      hunk.commit_id = commit_id
    end
    file_change.commit_id = commit_id
    if target[path] then
      vim.list_extend(target[path].hunks, file_change.hunks)
      -- diffs finish in any order; the uncommitted file ID wins for file-level actions
      if not commit_id then
        target[path].id = file_change.id
        target[path].commit_id = nil
      end
    else
      target[path] = file_change
    end
  end
end

local function emit()
  vim.api.nvim_exec_autocmds("User", { pattern = "ButlrStateChanged" })
end

function M.refresh(callback)
  if refresh_timer then
    refresh_timer:stop()
  end

  refresh_timer = vim.defer_fn(function()
    refresh_timer = nil
    M._do_refresh(callback)
  end, config.options.refresh_debounce_ms)
end

function M.refresh_now(callback)
  M._do_refresh(callback)
end

function M._do_refresh(callback)
  -- Phase 1: get status
  cli.run({ "status", "-f" }, {
    on_success = function(status_data)
      local parsed = parse_status(status_data)

      -- Collect commits from unintegrated branches
      local commit_sources = {}
      for _, branch in ipairs(parsed.branches) do
        for _, commit in ipairs(branch.commits) do
          local cli_id = commit.cliId or commit.commitId:sub(1, 7)
          local id_by_path = {}
          for _, change in ipairs(commit.changes or {}) do
            if change.filePath and change.cliId then
              id_by_path[change.filePath] = change.cliId
            end
          end
          table.insert(commit_sources, {
            cli_id = cli_id,
            branch_name = branch.name,
            id_by_path = id_by_path,
          })
        end
      end

      -- Phase 2: fetch uncommitted + committed diffs in parallel
      local total = 1 + #commit_sources
      local pending = total
      local all_hunks = {}

      local function try_finish()
        pending = pending - 1
        if pending > 0 then
          return
        end

        parsed.hunks = all_hunks
        M.data = parsed

        if parsed.conflicted and config.options.notify_conflicts then
          vim.notify("[butlr] conflicted commits detected", vim.log.levels.WARN)
        end

        emit()

        if callback then
          callback(M.data)
        end
      end

      -- `but diff <stack>` is unsupported; stack-assigned files are part of the
      -- plain uncommitted diff and get their branch from status.
      cli.run({ "diff" }, {
        on_success = function(data)
          local hunks = parse_diff(data, nil, parsed.uncommitted_ids)
          for path, file_change in pairs(hunks) do
            merge_hunks(all_hunks, { [path] = file_change }, parsed.assigned_branch[path])
          end
          try_finish()
        end,
        on_error = function()
          try_finish()
        end,
      })

      -- Committed diffs per commit
      for _, cs in ipairs(commit_sources) do
        cli.run({ "diff", cs.cli_id }, {
          on_success = function(data)
            local hunks = parse_diff(data, cs.cli_id, cs.id_by_path)
            merge_hunks(all_hunks, hunks, cs.branch_name, cs.cli_id)
            try_finish()
          end,
          on_error = function()
            try_finish()
          end,
        })
      end
    end,
    on_error = function()
      if callback then
        callback(M.data)
      end
    end,
  })
end

function M.update_from_status_after(status_data)
  if not status_data then
    return
  end
  -- Full refresh since stack assignments may have changed
  M._do_refresh()
end

function M.get_hunk_at_cursor()
  local buf = vim.api.nvim_get_current_buf()
  local file = vim.api.nvim_buf_get_name(buf)
  local rel = vim.fn.fnamemodify(file, ":.")
  local file_data = M.data.hunks[rel]
  if not file_data then
    return nil
  end

  local cursor_line = vim.api.nvim_win_get_cursor(0)[1]
  local committed_match
  for _, hunk in ipairs(file_data.hunks) do
    if cursor_line >= hunk.new_start and cursor_line < hunk.new_start + math.max(hunk.new_lines, 1) then
      if not hunk.commit_id then
        return hunk, file_data
      end
      committed_match = committed_match or hunk
    end
  end
  return committed_match, file_data
end

return M
