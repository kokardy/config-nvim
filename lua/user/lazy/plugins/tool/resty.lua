-- rest http
local function extract_endpoint_name(buf_lines, target_row)
  for i = target_row, 1, -1 do
    local line = buf_lines[i]
    if line and vim.startswith(line, "###") then
      local name = line:gsub("^###%s*", ""):gsub("^#+%s*", "")
      name = vim.trim(name)
      -- ASCII記号や空白を _ に置換（UTF-8マルチバイト文字は保持）
      name = name:gsub("[^%w%-%.\128-\255]+", "_")
      name = name:gsub("_+", "_"):gsub("^[%._]+", ""):gsub("[%._]+$", "")
      if name ~= "" then
        return name
      end
      return nil
    end
  end
  return nil
end

local function build_curl_command(verbose)
  local mode = vim.fn.mode()
  local buf_lines = vim.api.nvim_buf_get_lines(0, 0, -1, true)
  local lines, row, target_row
  if mode == "v" or mode == "V" or mode == "\22" then
    local start_line = math.min(vim.fn.line("v"), vim.fn.line("."))
    local end_line = math.max(vim.fn.line("v"), vim.fn.line("."))
    lines = vim.api.nvim_buf_get_lines(0, start_line - 1, end_line, false)
    row = 1
    target_row = start_line
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
  else
    lines = buf_lines
    row = vim.api.nvim_win_get_cursor(0)[1]
    target_row = row
  end

  local result = require("resty.parser").parse(lines, row)
  if require("resty.diagnostic").check_errors(0, result) then
    return nil
  end

  local req = vim.tbl_deep_extend("force", {}, result.request, { dry_run = true })
  local raw_args = require("plenary.curl").request(req.url, req)

  local curl_args = { "curl" }
  local cmd_parts = { "curl" }
  if verbose then
    table.insert(curl_args, "-v")
    table.insert(cmd_parts, "-v")
  end

  local i = 1
  while i <= #raw_args do
    local arg = raw_args[i]
    if arg == "-D" then
      i = i + 2
    elseif verbose and (arg == "-v" or arg == "--verbose") then
      i = i + 1
    else
      table.insert(curl_args, arg)
      if arg:match("^[%w%-%._/]+$") then
        table.insert(cmd_parts, arg)
      else
        table.insert(cmd_parts, vim.fn.shellescape(arg))
      end
      i = i + 1
    end
  end

  return {
    args = curl_args,
    cmd = table.concat(cmd_parts, " "),
    endpoint_name = extract_endpoint_name(buf_lines, target_row),
  }
end

local function copy_curl_command(verbose)
  local built = build_curl_command(verbose)
  if not built then
    return nil
  end

  vim.fn.setreg("+", built.cmd)
  vim.fn.setreg('"', built.cmd)
  vim.notify("Copied curl command:\n" .. built.cmd, vim.log.levels.INFO)
  return built.cmd
end

local function run_curl_and_save()
  local built = build_curl_command(true)
  if not built then
    return
  end

  local output_dir = "/tmp/resty"
  vim.fn.mkdir(output_dir, "p")

  local timestamp = os.date("%Y%m%d_%H%M%S")
  local filename
  if built.endpoint_name and built.endpoint_name ~= "" then
    filename = string.format("%s_%s.log", timestamp, built.endpoint_name)
  else
    filename = string.format("%s.log", timestamp)
  end
  local output_path = output_dir .. "/" .. filename

  vim.system(built.args, { text = false }, function(obj)
    vim.schedule(function()
      local parts = {}
      if obj.stderr and obj.stderr ~= "" then
        table.insert(parts, obj.stderr)
      end
      if obj.stdout and obj.stdout ~= "" then
        if #parts > 0 and not obj.stderr:match("\n$") then
          table.insert(parts, "\n")
        end
        table.insert(parts, obj.stdout)
      end
      local content = table.concat(parts, "")

      local f, err = io.open(output_path, "wb")
      if not f then
        vim.notify("Failed to save curl output: " .. tostring(err), vim.log.levels.ERROR)
        return
      end
      f:write(content)
      f:close()

      if obj.code == 0 then
        vim.notify("Saved curl output to:\n" .. output_path, vim.log.levels.INFO)
      else
        vim.notify(
          string.format("curl exited with code %d. Saved output to:\n%s", obj.code, output_path),
          vim.log.levels.WARN
        )
      end
    end)
  end)
end

return {
  "lima1909/resty.nvim",
  dependencies = { "nvim-lua/plenary.nvim" },
  init = function()
    vim.filetype.add({
      extension = {
        http = "http",
        resty = "resty",
      },
    })
  end,
  ft = { "http", "resty" },
  cmd = { "Resty" },
  keys = {
    { "<leader>Rs", ":Resty run<CR>", mode = { "n", "v" }, desc = "Resty: Run request" },
    { "<leader>Rl", "<cmd>Resty last<CR>", desc = "Resty: Run last request" },
    { "<leader>Rf", "<cmd>Resty favorite<CR>", desc = "Resty: View favorites" },
    { "<leader>Rc", function() copy_curl_command(false) end, mode = { "n", "v" }, desc = "Resty: Copy curl command" },
    { "<leader>Rr", run_curl_and_save, mode = { "n", "v" }, desc = "Resty: Run curl (-v) and save output" },
  },
  opts = {},
}
