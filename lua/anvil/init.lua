-------------------------------------------------------------------------------
-- A Neovim plugin to run Makefile targets or shell commands asynchronously.
--
-- Author: Andrey Ugolnik
-- License: MIT
-- GitHub: https://github.com/reybits/
--

local M = {}

---@public
---@class Options
---@field mode? string                          Mode to run the command in: "auto" or "term".
---@field log_to_qf? boolean                    Whether to log output to quickfix list.
---@field open_qf_on_success? boolean           Whether to open quickfix list on successful completion.
---@field open_qf_on_error? boolean             Whether to open quickfix list on error.
---@field close_on_success? boolean             Whether to close the terminal window on successful completion.
---@field close_on_error? boolean               Whether to close the terminal window on error.
---@field cwd? string                            Working directory for the command (nil = Neovim's cwd).
---@field term_height? number                   Terminal window height as a ratio of editor height (0.0-1.0).
---@field timeout? number                       Timeout in seconds (0 = no timeout).
---@field qf_max_lines? number                  Max lines to load into quickfix (0 = unlimited). Keeps the tail.
---@field title? string                         Title for the notification.
---@field on_exit? fun(code:number, o?:Options) Optional callback function.
M.options = {
    mode = "term", -- "auto" | "term"
    log_to_qf = false,
    open_qf_on_success = false,
    open_qf_on_error = false,
    close_on_success = false,
    close_on_error = false,
    term_height = 0.3,
    timeout = 0,
    qf_max_lines = 10000,
    title = "Command",
    on_exit = function(code, o)
        local title = o.title or "Anvil"
        if code == 0 then
            vim.notify(title .. " completed successfully.", vim.log.levels.INFO)
            if o.open_qf_on_success then
                vim.cmd("copen")
            end
        else
            vim.notify(title .. " failed with exit code: " .. code, vim.log.levels.ERROR)
            if o.open_qf_on_error then
                vim.cmd("copen")
            end
        end
    end,
}

--------------------------------------------------------------------------------

---@private
---@type boolean Indicates whether a job is currently running.
local isRunning = false

---@private
---@type table|nil State of the currently running job.
local currentJob = nil

---
function M.isRunning()
    return isRunning
end

---@private
---@class JobOptions
---@field pidfile string        Temporary file to write the exit code to.
---@field logfile string        Output file for logging.
---@field term_win number|nil   Terminal window ID.
---@field term_buf number|nil   Terminal buffer ID.
---@field term_job number|nil   Terminal job ID.
---@field tmux_pane string|nil  Tmux pane ID (e.g. "%5").
---@field timer userdata|nil    Polling timer.

---Clean up job state and temporary files.
---@private
---@param job_opts JobOptions
local function cleanup_job(job_opts)
    if job_opts.timer then
        job_opts.timer:stop()
        job_opts.timer:close()
        job_opts.timer = nil
    end
    os.remove(job_opts.pidfile)
    if not job_opts.keep_logfile then
        os.remove(job_opts.logfile)
    end
    currentJob = nil
    isRunning = false
end

---Stop the currently running job.
function M.stop()
    if not isRunning or not currentJob then
        vim.notify("No job is running.", vim.log.levels.INFO)
        return
    end

    local job_opts = currentJob.job_opts

    -- Kill tmux pane if running in tmux mode
    if job_opts.tmux_pane then
        vim.fn.system("tmux kill-pane -t " .. vim.fn.shellescape(job_opts.tmux_pane))
    end

    -- Kill the terminal job process
    if job_opts.term_job and vim.fn.jobwait({ job_opts.term_job }, 0)[1] == -1 then
        vim.fn.jobstop(job_opts.term_job)
    end

    -- Close terminal window/buffer
    if job_opts.term_win and vim.api.nvim_win_is_valid(job_opts.term_win) then
        vim.api.nvim_win_close(job_opts.term_win, true)
    end
    if job_opts.term_buf and vim.api.nvim_buf_is_valid(job_opts.term_buf) then
        vim.api.nvim_buf_delete(job_opts.term_buf, { force = true })
    end

    cleanup_job(job_opts)
    vim.notify("Job stopped.", vim.log.levels.WARN)
end

---Wait for the job to finish by polling the temporary file for the exit code.
---@private
---@param job_opts JobOptions Options for waiting for the job.
---@param options Options     Plugin options.
local function wait_for_job(job_opts, options)
    local timer = vim.uv.new_timer()
    if timer == nil then
        return
    end

    job_opts.timer = timer
    local start_time = vim.uv.now() -- milliseconds

    local function check_job_finish()
        -- check for timeout
        if options.timeout > 0 then
            local elapsed = (vim.uv.now() - start_time) / 1000
            if elapsed >= options.timeout then
                vim.notify("Job timed out after " .. options.timeout .. "s.", vim.log.levels.ERROR)
                M.stop()
                return
            end
        end

        local f = io.open(job_opts.pidfile, "r")
        if f == nil then
            return
        end

        local content = f:read("*a")
        f:close()
        if content == nil or content == "" then
            return
        end

        -- read the exit code from the temporary file
        local code = tonumber(content) or 0

        -- forward the output to the quickfix list if needed
        if options.log_to_qf then
            local o = io.open(job_opts.logfile, "r")
            if o then
                local lines = {}
                local total = 0
                for line in o:lines() do
                    table.insert(lines, line)
                    total = total + 1
                end
                o:close()

                local max = options.qf_max_lines or 0
                local truncated = max > 0 and total > max
                if truncated then
                    -- Keep only the tail (most relevant for build errors)
                    local start = total - max + 1
                    lines = vim.list_slice(lines, start)
                    table.insert(lines, 1, string.format(
                        "--- Truncated: showing last %d of %d lines. Full log: %s ---",
                        max, total, job_opts.logfile
                    ))
                    -- Preserve the full logfile for manual inspection
                    job_opts.keep_logfile = true
                end

                vim.fn.setqflist({}, "r", { title = "Make Output", lines = lines })
            end
        end

        -- close the terminal window if the job succeeded
        if job_opts.term_win ~= nil and job_opts.term_buf ~= nil then
            if
                (code == 0 and options.close_on_success)
                or (code ~= 0 and options.close_on_error)
            then
                if vim.api.nvim_win_is_valid(job_opts.term_win) then
                    vim.api.nvim_win_close(job_opts.term_win, true)
                end
                if vim.api.nvim_buf_is_valid(job_opts.term_buf) then
                    vim.api.nvim_buf_delete(job_opts.term_buf, { force = true })
                end
            end
        end

        -- notify the user of the exit code
        options.on_exit(code, options)

        cleanup_job(job_opts)
    end

    timer:start(500, 500, vim.schedule_wrap(check_job_finish))
end

--------------------------------------------------------------------------------

M.shouldUseTmux = function(options)
    if options.mode == "auto" then
        return os.getenv("TMUX") ~= nil
    elseif options.mode == "term" then
        return false
    end

    return false
end

--------------------------------------------------------------------------------

local function runInTmux(cmd, job_opts, options)
    -- FIXME: Investigate how to grab user command exit code (not tee or shell) reliably in tmux pane.
    local pidfile = vim.fn.shellescape(job_opts.pidfile)
    local logfile = vim.fn.shellescape(job_opts.logfile)
    local height_pct = math.floor((options.term_height or 0.3) * 100)

    -- Use -P -F to capture the stable pane ID, then return focus to the previous pane.
    local tmux_cmd = string.format(
        "tmux split-window -v -l %d%% -P -F '#{pane_id}' "
            .. "\"sh -c '{ %s 2>&1; echo $? >&3; } 3>%s | tee %s'\"",
        height_pct,
        cmd,
        pidfile,
        logfile
    )

    local pane_id = vim.fn.system(tmux_cmd):gsub("%s+", "")
    if vim.v.shell_error == 0 and pane_id ~= "" then
        job_opts.tmux_pane = pane_id
        vim.fn.system("tmux select-pane -l")
    end
end

local function runInTerm(cmd, job_opts, options)
    local prev_win = vim.api.nvim_get_current_win()

    local pidfile = vim.fn.shellescape(job_opts.pidfile)
    local logfile = vim.fn.shellescape(job_opts.logfile)
    local term_cmd = string.format(
        "terminal sh -c '{ %s 2>&1; echo $? >&3; } 3>%s | tee %s'",
        cmd,
        pidfile,
        logfile
    )

    -- make split for terminal window and run terminal command
    vim.cmd("split | " .. term_cmd)
    job_opts.term_buf = vim.api.nvim_get_current_buf()
    job_opts.term_win = vim.api.nvim_get_current_win()
    job_opts.term_job = vim.bo[job_opts.term_buf].channel

    -- scroll to the bottom
    vim.cmd("normal G")

    -- move terminal window to the bottom
    vim.cmd("wincmd J")

    -- resize terminal window to configured height
    local height = math.floor((options.term_height or 0.3) * vim.o.lines)
    vim.cmd("resize " .. height)

    -- return focus to previous window
    if vim.api.nvim_win_is_valid(prev_win) then
        vim.api.nvim_set_current_win(prev_win)
    end
end

--------------------------------------------------------------------------------

---Run a Makefile rule asynchronously.
---@param cmd string|nil   The command or Make target to run. If nil, defaults to "make".
---@param options? Options Optional table of options, e.g. { log_to_qf = true, mode = "auto", on_exit = funciton(code:number,title?:string) }.
M.run = function(cmd, options)
    -- default command is "make"
    cmd = cmd or "make"
    options = vim.tbl_deep_extend("force", {}, M.options, options or {})

    -- prepend cd if a working directory is specified
    if options.cwd then
        cmd = "cd " .. vim.fn.shellescape(options.cwd) .. " && " .. cmd
    end

    if isRunning then
        vim.notify("A command is already running.", vim.log.levels.WARN)
        return
    end

    local use_tmux = M.shouldUseTmux(options)

    local job_opts = {
        pidfile = vim.fn.tempname() .. ".pid",
        logfile = vim.fn.tempname() .. ".log",
    }

    os.remove(job_opts.pidfile)
    if options.log_to_qf then
        os.remove(job_opts.logfile)
    end

    isRunning = true

    currentJob = { job_opts = job_opts, options = options }

    if use_tmux then
        runInTmux(cmd, job_opts, options)
    else
        runInTerm(cmd, job_opts, options)
    end

    -- wait for the command to finish
    wait_for_job(job_opts, options)
end

--------------------------------------------------------------------------------

--- Setup the plugin.
function M.setup(options)
    M.options = vim.tbl_deep_extend("force", M.options, options or {})

    -- bind commands to our lua functions
    vim.api.nvim_create_user_command("Anvil", function(opts)
        -- treat all arguments as a command and its arguments
        local cmd = nil
        if #opts.fargs ~= 0 then
            cmd = table.concat(opts.fargs, " ")
        end

        M.run(cmd, M.options)
    end, { nargs = "*", desc = "Run a command" })

    vim.api.nvim_create_user_command("AnvilStop", function()
        M.stop()
    end, { desc = "Stop the running job" })
end

return M
