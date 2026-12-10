local function is_alive_terminal(buf)
  if not vim.api.nvim_buf_is_valid(buf) or not vim.api.nvim_buf_is_loaded(buf) then
    return false
  end
  if vim.bo[buf].buftype ~= "terminal" then
    return false
  end
  local chan = vim.bo[buf].channel
  return chan ~= nil and chan > 0 and vim.fn.jobwait({ chan }, 0)[1] == -1
end

local function is_ai_terminal(buf)
  local name = vim.api.nvim_buf_get_name(buf)
  return name:match("claude") ~= nil or name:match("agy") ~= nil
end

local function collect_visible_terminals()
  local visible_ai, visible_other = {}, {}
  local seen = {}

  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if not seen[buf] and is_alive_terminal(buf) then
      seen[buf] = true
      if is_ai_terminal(buf) then
        table.insert(visible_ai, buf)
      else
        table.insert(visible_other, buf)
      end
    end
  end

  return visible_ai, visible_other, seen
end

local function find_target_terminals(opts)
  opts = opts or {}
  local visible_ai, visible_other, seen = collect_visible_terminals()

  if #visible_ai > 0 then
    return visible_ai
  end
  if #visible_other > 0 then
    return visible_other
  end
  if opts.visible_only then
    return {}
  end

  -- 表示中に無ければ裏にある実行中ターミナルを探す（claude / agy を優先）
  local hidden_ai, hidden_other = {}, {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if not seen[buf] and is_alive_terminal(buf) then
      if is_ai_terminal(buf) then
        table.insert(hidden_ai, buf)
      else
        table.insert(hidden_other, buf)
      end
    end
  end

  if #hidden_ai > 0 then
    return hidden_ai
  end
  return hidden_other
end

local function find_all_visible_terminals()
  local visible_ai, visible_other = collect_visible_terminals()
  local all = {}
  for _, buf in ipairs(visible_ai) do
    table.insert(all, buf)
  end
  for _, buf in ipairs(visible_other) do
    table.insert(all, buf)
  end
  return all
end

local function format_terminal_item(buf)
  return string.format("[%d] %s", buf, vim.api.nvim_buf_get_name(buf))
end

local function short_terminal_name(buf)
  local full = vim.api.nvim_buf_get_name(buf)
  local name = full:match(":([^:]+)$") or full
  if name == "" then
    name = "terminal"
  end
  if #name > 40 then
    name = name:sub(1, 37) .. "..."
  end
  return name
end

local function send_raw_to_buf(buf, seq)
  if not is_alive_terminal(buf) then
    return false
  end
  local ok = pcall(vim.api.nvim_chan_send, vim.bo[buf].channel, seq)
  return ok
end

local function send_text_to_buf(buf, text, submit)
  local chan = vim.bo[buf].channel
  -- Bracketed Paste で囲む（Claude の Vim NORMAL モードや複数行入力に対応）
  local payload = "\27[200~" .. text .. "\27[201~"
  vim.api.nvim_chan_send(chan, payload)
  if submit then
    vim.defer_fn(function()
      if is_alive_terminal(buf) then
        vim.api.nvim_chan_send(chan, "\r")
      end
    end, 150)
  end
end

local function send_selection(opts)
  opts = opts or {}
  local lines = vim.fn.getregion(vim.fn.getpos("v"), vim.fn.getpos("."), { type = vim.fn.mode() })
  local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
  vim.api.nvim_feedkeys(esc, "nx", false)

  local text = table.concat(lines, "\n")
  if text == "" then
    return
  end

  local targets = find_target_terminals()
  if #targets == 0 then
    vim.notify("送信可能なターミナルバッファが見つかりません", vim.log.levels.WARN)
    return
  elseif #targets == 1 then
    send_text_to_buf(targets[1], text, opts.submit)
  else
    vim.ui.select(targets, {
      prompt = "送信先のターミナルを選択:",
      format_item = format_terminal_item,
    }, function(choice)
      if choice then
        send_text_to_buf(choice, text, opts.submit)
      end
    end)
  end
end

local remote_state = nil
local open_remote

local REMOTE_KEY_SEQUENCES = {
  { "k", "\27[A" },
  { "<Up>", "\27[A" },
  { "j", "\27[B" },
  { "<Down>", "\27[B" },
  { "l", "\27[C" },
  { "<Right>", "\27[C" },
  { "h", "\27[D" },
  { "<Left>", "\27[D" },
  { "<CR>", "\r" },
  { "<Space>", " " },
  { "<Tab>", "\t" },
  { "<S-Tab>", "\27[Z" },
  { "e", "\27" },
  { "<C-c>", "\3" },
  { "1", "1" },
  { "2", "2" },
  { "3", "3" },
  { "4", "4" },
  { "5", "5" },
  { "6", "6" },
  { "7", "7" },
  { "8", "8" },
  { "9", "9" },
}

local REMOTE_SCROLL_ACTIONS = {
  { "<C-u>", "<C-u>" },      -- 半画面上スクロール
  { "<C-d>", "<C-d>" },      -- 半画面下スクロール
  { "<C-b>", "<C-b>" },      -- 1画面上スクロール
  { "<PageUp>", "<C-b>" },   -- 1画面上スクロール
  { "<C-f>", "<C-f>" },      -- 1画面下スクロール
  { "<PageDown>", "<C-f>" }, -- 1画面下スクロール
  { "<C-y>", "<C-y>" },      -- 1行上スクロール
  { "<C-e>", "<C-e>" },      -- 1行下スクロール
  { "G", "Gzb" },            -- 最下段へ移動（カーソルが既に最終行でも最下段表示に揃える）
  { "gg", "gg" },            -- 最上段へ移動
}

local REMOTE_NOP_KEYS = {
  "i", "I", "a", "A", "o", "O",
  "c", "C", "d", "D", "x", "X",
  "p", "P", "u", "r", "R",
  "v", "V", "<C-v>", ":", "/",
}

local function remote_win_layout(lines)
  local max_width = 0
  for _, line in ipairs(lines) do
    local w = vim.fn.strdisplaywidth(line)
    if w > max_width then
      max_width = w
    end
  end

  local width = math.min(max_width + 1, math.max(20, vim.o.columns - 4))
  local has_tabline = vim.o.showtabline == 2 or (vim.o.showtabline == 1 and #vim.api.nvim_list_tabpages() > 1)
  local row = has_tabline and 1 or 0
  local col = math.max(0, vim.o.columns - 1)

  return {
    relative = "editor",
    anchor = "NE",
    row = row,
    col = col,
    width = width,
    height = #lines,
  }
end

local function close_remote(restore_focus)
  if not remote_state then
    return
  end
  local state = remote_state
  remote_state = nil

  pcall(vim.api.nvim_clear_autocmds, { group = "SendTerminalRemote" })

  if state.win and vim.api.nvim_win_is_valid(state.win) then
    pcall(vim.api.nvim_win_close, state.win, true)
  end
  if state.buf and vim.api.nvim_buf_is_valid(state.buf) then
    pcall(vim.api.nvim_buf_delete, state.buf, { force = true })
  end
  if restore_focus and state.prev_win and vim.api.nvim_win_is_valid(state.prev_win) then
    pcall(vim.api.nvim_set_current_win, state.prev_win)
  end
end

local function find_target_win(buf)
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf then
      return win
    end
  end
  return nil
end

local function send_remote_key(seq)
  if not remote_state then
    return
  end
  if not send_raw_to_buf(remote_state.target_buf, seq) then
    close_remote(true)
    vim.notify("送信先ターミナルが終了しました", vim.log.levels.WARN)
  end
end

local function scroll_remote_target(normal_cmd)
  if not remote_state then
    return
  end
  if not vim.api.nvim_buf_is_valid(remote_state.target_buf) then
    close_remote(true)
    vim.notify("送信先ターミナルが終了しました", vim.log.levels.WARN)
    return
  end
  local target_win = find_target_win(remote_state.target_buf)
  if not target_win then
    vim.notify("送信先ターミナルのウィンドウが表示されていません", vim.log.levels.WARN)
    return
  end
  local keys = vim.api.nvim_replace_termcodes(normal_cmd, true, false, true)
  pcall(vim.api.nvim_win_call, target_win, function()
    vim.cmd.normal({ args = { keys }, bang = true })
  end)
end

local function setup_remote_keymaps(guide_buf)
  local kopts = { buffer = guide_buf, nowait = true, silent = true }

  for _, mapping in ipairs(REMOTE_KEY_SEQUENCES) do
    local lhs, seq = mapping[1], mapping[2]
    vim.keymap.set("n", lhs, function()
      send_remote_key(seq)
    end, kopts)
  end

  for _, mapping in ipairs(REMOTE_SCROLL_ACTIONS) do
    local lhs, cmd = mapping[1], mapping[2]
    vim.keymap.set("n", lhs, function()
      scroll_remote_target(cmd)
    end, kopts)
  end

  for _, lhs in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", lhs, function()
      close_remote(true)
    end, kopts)
  end

  vim.keymap.set("n", "s", function()
    if not remote_state then
      return
    end
    local targets = find_all_visible_terminals()
    if #targets <= 1 then
      vim.notify("他に表示中のターミナルがありません", vim.log.levels.INFO)
      return
    end

    local saved_prev_win = remote_state.prev_win
    local saved_target = remote_state.target_buf
    close_remote(true)

    vim.ui.select(targets, {
      prompt = "リモコン操作するターミナルを選択:",
      format_item = format_terminal_item,
    }, function(choice)
      if choice then
        open_remote(choice, saved_prev_win)
      elseif is_alive_terminal(saved_target) then
        open_remote(saved_target, saved_prev_win)
      end
    end)
  end, kopts)

  for _, lhs in ipairs(REMOTE_NOP_KEYS) do
    vim.keymap.set("n", lhs, "<Nop>", kopts)
  end
end

open_remote = function(target_buf, prev_win)
  if remote_state then
    close_remote(false)
  end

  prev_win = (prev_win and vim.api.nvim_win_is_valid(prev_win)) and prev_win or vim.api.nvim_get_current_win()

  if not is_alive_terminal(target_buf) then
    vim.notify("送信先ターミナルが終了しています", vim.log.levels.WARN)
    return
  end

  local lines = {
    string.format(" Target: [%d] %s", target_buf, short_terminal_name(target_buf)),
    " hjkl/矢印:移動  Enter:決定  Space:選択  1-9:番号",
    " C-u/d:半画面  C-b/f:全画面  C-y/e:1行  G/gg:最下/上",
    " Tab/S-Tab:切替  e:Esc  C-c:中断  s:送信先  q/Esc:終了",
  }

  local guide_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[guide_buf].buftype = "nofile"
  vim.bo[guide_buf].bufhidden = "wipe"
  vim.bo[guide_buf].swapfile = false
  vim.bo[guide_buf].filetype = "send_terminal_remote"
  vim.api.nvim_buf_set_lines(guide_buf, 0, -1, false, lines)
  vim.bo[guide_buf].modifiable = false
  vim.bo[guide_buf].readonly = true

  local win_opts = vim.tbl_extend("force", remote_win_layout(lines), {
    style = "minimal",
    border = "rounded",
    title = " Terminal Remote ",
    title_pos = "center",
    zindex = 200,
  })
  local guide_win = vim.api.nvim_open_win(guide_buf, true, win_opts)
  vim.wo[guide_win].winblend = 0
  vim.wo[guide_win].cursorline = false
  vim.wo[guide_win].wrap = false

  remote_state = {
    win = guide_win,
    buf = guide_buf,
    target_buf = target_buf,
    prev_win = prev_win,
  }

  setup_remote_keymaps(guide_buf)

  local augroup = vim.api.nvim_create_augroup("SendTerminalRemote", { clear = true })
  vim.api.nvim_create_autocmd({ "WinLeave", "BufLeave" }, {
    group = augroup,
    buffer = guide_buf,
    once = true,
    callback = function()
      close_remote(false)
    end,
  })
  vim.api.nvim_create_autocmd("VimResized", {
    group = augroup,
    callback = function()
      if remote_state and vim.api.nvim_win_is_valid(remote_state.win) and vim.api.nvim_buf_is_valid(remote_state.buf) then
        local cur_lines = vim.api.nvim_buf_get_lines(remote_state.buf, 0, -1, false)
        pcall(vim.api.nvim_win_set_config, remote_state.win, remote_win_layout(cur_lines))
      end
    end,
  })
end

local function start_remote()
  if remote_state then
    close_remote(true)
    return
  end

  local prev_win = vim.api.nvim_get_current_win()
  local targets = find_target_terminals({ visible_only = true })
  if #targets == 0 then
    vim.notify("表示中の送信可能なターミナルバッファが見つかりません", vim.log.levels.WARN)
    return
  elseif #targets == 1 then
    open_remote(targets[1], prev_win)
  else
    vim.ui.select(targets, {
      prompt = "リモコン操作するターミナルを選択:",
      format_item = format_terminal_item,
    }, function(choice)
      if choice then
        open_remote(choice, prev_win)
      end
    end)
  end
end

-- 貼り付けのみ（指示を書き足してから手動で Enter）
vim.keymap.set("x", "<Leader>s", function()
  send_selection({ submit = false })
end, { desc = "Send selection to AI terminal (paste only)" })

-- 貼り付け + 遅延 Enter で即送信
vim.keymap.set("x", "<Leader>S", function()
  send_selection({ submit = true })
end, { desc = "Send selection to AI terminal and submit" })

-- リモコンモード（表示中のターミナルへ矢印・Enter 等を送信・スクロール操作）
vim.keymap.set("n", "<Leader>tr", start_remote, { desc = "Terminal Remote Control" })
