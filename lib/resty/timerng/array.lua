local utils = require("resty.timerng.utils")

local utils_table_new = utils.table_new
local utils_table_clear = utils.table_clear

local table_insert = table.insert
local table_remove = table.remove

local error = error
local setmetatable = setmetatable

local array_pool = {}

---@class resty.timerng.array
---@field elts table
---@field first integer
---@field last integer
local _M = {}

local meta_table = {
    __index = _M,
}


---stateless iterator for the array
---@param array resty.timerng.array
---@param index? integer current index (nil to start)
---@return integer? next_index
---@return any? value
function _M.next(array, index)
    if index == nil then
        index = 0
    end

    if array.nelts < index then
        return nil
    end

    if index + 1 > array.nelts then
        return nil
    end

    return index + 1, array.elts[index]
end


---@return integer
function _M:length()
    return self.last - self.first + 1
end



---@return boolean
function _M:is_empty()
    return self.first > self.last
end


---@param value any
function _M:push_left (value)
    local first = self.first - 1
    self.first = first
    self.elts[first] = value
end


---@param value any
function _M:push_right(value)
    local last = self.last + 1
    self.last = last
    self.elts[last] = value
end


---@return any value
function _M:pop_left ()
    local first = self.first

    if first > self.last then
        error("list is empty")
    end

    local value = self.elts[first]
    self.elts[first] = nil
    self.first = first + 1
    return value
end


---@return any value
function _M:pop_right()
    local last = self.last

    if self.first > last then
        error("list is empty")
    end

    local value = self.elts[last]
    self.elts[last] = nil
    self.last = last - 1
    return value
end


---create or reuse an array from the pool
---@param n? integer initial capacity (default 8)
---@return resty.timerng.array
function _M.new(n)
    if n == nil then
        n = 8
    end

    local self = table_remove(array_pool)

    if self then
        return self
    end

    self = {
        elts = utils_table_new(n, 0),
        first = 0,
        last = -1,
    }

    return setmetatable(self, meta_table)
end


---clear and return this array to the pool
function _M:release()
    utils_table_clear(self.elts)
    self.first = 0
    self.last = -1
    table_insert(array_pool, self)
end


---move all elements from src into dst
---@param dst resty.timerng.array
---@param src? resty.timerng.array
function _M.merge(dst, src)
    if src == nil then
        return
    end

    while not src:is_empty() do
        dst:push_left(src:pop_left())
    end
end


return _M
