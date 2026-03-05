local utils = require("resty.timerng.utils")

local ngx_log = ngx.log
local ngx_ERR = ngx.ERR

local utils_table_deepcopy = utils.table_deepcopy
local utils_convert_second_to_step = utils.convert_second_to_step
local utils_get_avg = utils.get_avg
local utils_get_variance =  utils.get_variance

local table_unpack = table.unpack
local table_concat = table.concat
local table_insert = table.insert
local table_remove = table.remove

local debug_getinfo = debug.getinfo

local math_max = math.max
local math_min = math.min
local math_floor = math.floor

local pcall = pcall

local ngx_now = ngx.now
local ngx_update_time = ngx.update_time
local ngx_worker_exiting = ngx.worker.exiting

local setmetatable = setmetatable
local tostring = tostring
local pairs = pairs

local string_sub = string.sub
local string_format = string.format
local string_len = string.len

local NAME_COUNTER = 0
local MAX_CALLSTACK_DEPTH = 128

---@class resty.timerng.job
---@field _enable boolean
---@field _cancel boolean
---@field _running boolean
---@field _immediate boolean
---@field _once boolean
---@field name string
---@field callback function
---@field delay number
---@field debug boolean
---@field steps integer
---@field next_pointers? table<string, integer>
---@field argc integer
---@field argv table
---@field stats resty.timerng.job.stats
---@field meta resty.timerng.job.meta

---@class resty.timerng.job.stats
---@field elapsed_time resty.timerng.job.elapsed_time
---@field runs integer
---@field finish integer
---@field last_err_msg string

---@class resty.timerng.job.elapsed_time
---@field avg number
---@field max number
---@field min number
---@field variance number

---@class resty.timerng.job.meta
---@field name string
---@field callstack string

local _M = {}


---@param job resty.timerng.job
---@return string
local function job_tostring(job)
    local stats = job.stats
    local elapsed_time = stats.elapsed_time
    local meta = job.meta

    local tbl = {
        "name = ",                      tostring(job.name),
        ", enable = ",                  tostring(job._enable),
        ", cancel = ",                  tostring(job._cancel),
        ", once = ",                    tostring(job._once),
        ", steps = ",                   tostring(job.steps),
        ", meta.name = ",               tostring(meta.name),
    }

    for wheel_id, pointer in pairs(job.next_pointers) do
        local str = string_format(", next_pointer.%s = %s",
                                  tostring(wheel_id),
                                  tostring(pointer))
        table_insert(tbl, str)
    end

    for k, v in pairs(elapsed_time) do
        local str = string_format(", elapsed_time.%s = %s",
                                  tostring(k),
                                  tostring(v))
        table_insert(tbl, str)
    end

    -- return a local variable instead of tail call
    -- to avoid NYI: return to lower frame
    local str = table_concat(tbl)
    return str
end


local meta_table = {
    __index = _M,
    __tostring = job_tostring,
}


---populate debug metadata (callstack info) on a job
---@param job resty.timerng.job
local function job_create_meta(job)
    local meta = job.meta

    -- job_create_meta + job.new + create + once | every = 4
    -- function `create` in file `lib/resty/timer/init.lua`
    local base_callstack_level = 4

    local callstack = {}

    for i = 1, MAX_CALLSTACK_DEPTH do
        local info = debug_getinfo(i + base_callstack_level, "nSl")

        if not info or info.short_src == "[C]" then
            break
        end

        local str = string_format("%s:%d:%s();",
                                  info.source,
                                  info.currentline,
                                  info.name or info.what)

        table_insert(callstack, str)
    end

    -- remove the last ';'
    local top = callstack[1]
    callstack[1] = string_sub(top, 1, string_len(top) -  1)

    -- has at least one callstack
    if #callstack > 0 then
        -- like `init.lua:128:start_timer()`
        meta.name = callstack[1]
    end

    local _callstack = callstack
    callstack = {}

    -- to adjust the order of raw data of flamegraph
    for _ = 1, #_callstack do
        table_insert(callstack, table_remove(_callstack))
    end

    meta.callstack = table_concat(callstack, nil)
end


---recalculate the wheel pointer positions for when the job expires
---@param job resty.timerng.job
---@param wheel_group resty.timerng.wheel.group
local function job_re_cal_next_pointer(job, wheel_group)
    local lowest_wheel = wheel_group.lowest_wheel

    job.next_pointers = lowest_wheel:cal_pointer_cascade(job.steps)
end


function _M:pause()
    self._enable = false
end


function _M:cancel()
    self._enable = false
    self._cancel = true
end


function _M:enable()
    self._enable = true
    self._cancel = false
end


---@return boolean
function _M:is_running()
    return self._running
end


---@return boolean
function _M:is_enabled()
    return self._enable
end


---@return boolean
function _M:is_oneshot()
    return self._once
end


---@return boolean
function _M:is_cancelled()
    return self._cancel
end


---@return boolean
function _M:is_runnable()
    return self:is_enabled()       and
           not self:is_cancelled() and
           not self:is_running()
end


---@return boolean
function _M:is_immediate()
    return self._immediate
end


---@return resty.timerng.job.meta
function _M:get_metadata()
    return utils_table_deepcopy(self.meta)
end


---@return resty.timerng.job.stats
function _M:get_stats()
    return utils_table_deepcopy(self.stats)
end


---@param wheel_id string
---@return integer? pointer
function _M:get_next_pointer(wheel_id)
    return self.next_pointers[wheel_id]
end


---@param wheels resty.timerng.wheel.group
function _M:re_cal_next_pointer(wheels)
    job_re_cal_next_pointer(self, wheels)
end


---@param wheels resty.timerng.wheel.group
---@param name? string timer name (auto-generated if nil)
---@param callback function
---@param delay number seconds until expiry
---@param once boolean true for one-shot, false for repeated
---@param debug boolean enable debug metadata
---@param argc integer number of extra callback arguments
---@param argv table extra callback arguments
---@return resty.timerng.job
function _M.new(wheels, name, callback, delay, once, debug, argc, argv)
    local self = {
        _enable = true,
        _cancel = false,
        _running = false,
        _immediate = delay == 0,
        name = name,
        callback = callback,
        delay = delay,
        debug = debug,
        steps = utils_convert_second_to_step(delay, wheels.resolution),

        -- a table
        -- map from `wheel_id` to `next_pointer`
        -- will be assigned by `self:re_cal_next_pointer()`
        next_pointers = nil,

        _once = once,
        argc = argc,
        argv = argv,
        stats = {
            elapsed_time = {
                avg = 0,
                max = -1,
                min = 9999999,
                variance = 0,
            },

            runs = 0,
            finish = 0,
            last_err_msg = "",
        },
        meta = {
            name = "debug off",
            callstack = "debug off",
        },
    }

    if debug then
        job_create_meta(self)
    end

    if self.name == nil then
        self.name = string_format("unix_timestamp=%f;counter=%d:meta=%s",
                                  math_floor(ngx_now() * 1000),
                                  NAME_COUNTER,
                                  self.meta.name)

        NAME_COUNTER = NAME_COUNTER + 1
    end

    if not self._immediate then
        job_re_cal_next_pointer(self, wheels)
    end

    -- return a local variable instead of tail call
    -- to avoid NYI: return to lower frame
    self = setmetatable(self, meta_table)
    return self
end


---run the job's callback and update stats
function _M:execute()
    local stats = self.stats
    local elapsed_time = stats.elapsed_time
    stats.runs = stats.runs + 1
    local start = ngx_now()

    if not self:is_runnable() then
        return
    end

    self._running = true

    local ok, err = pcall(self.callback, ngx_worker_exiting(),
                          table_unpack(self.argv, 1, self.argc))

    local finish = stats.finish

    if ok then
        finish = finish + 1

    else
        stats.last_err_msg = err
        ngx_log(ngx_ERR,
                "[timer-ng] failed to run timer ",
                self.name,
                ": ",
                err)
    end

    self._running = false
    stats.finish = finish

    if self.debug then
        ngx_update_time()
        local spend = ngx_now() - start

        elapsed_time.max = math_max(elapsed_time.max, spend)
        elapsed_time.min = math_min(elapsed_time.min, spend)

        local old_avg = elapsed_time.avg
        elapsed_time.avg = utils_get_avg(spend, finish, old_avg)

        local old_variance = elapsed_time.variance
        elapsed_time.variance =
            utils_get_variance(spend, finish, old_variance, old_avg)
    end

end


return _M