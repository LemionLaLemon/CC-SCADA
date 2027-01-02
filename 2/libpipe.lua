-- Draws pipes for mimic diagrams from their corner points, and works out which characters to use
--   { "type": "pipe", "points": [[5, 8], [12, 8], [12, 12]], "foreground": "lightGray" }
-- For branches, give a list of lines instead. Where they meet they're joined:
--   "points": [ [[5, 8], [20, 8]], [[12, 8], [12, 12]] ]

local module = {}

-- Squares of a block character: 1 2 / 4 8 / 16 and the last can't be lit.
-- Pipes run through the left and middle ones, so the left arm is already drawn by the cell before
local CENTER, UP, RIGHT, DOWN = 4, 1, 8, 16

local function addLine(cells, line)
    local function cell(x, y)
        cells[y] = cells[y] or {}
        cells[y][x] = cells[y][x] or {}
        return cells[y][x]
    end
    if #line < 2 then error("A pipe needs at least 2 points", 0) end
    for i = 2, #line do
        local x, y, toX, toY = line[i - 1][1], line[i - 1][2], line[i][1], line[i][2]
        if x ~= toX and y ~= toY then
            error(("Pipe can't go diagonally from %d, %d to %d, %d"):format(x, y, toX, toY), 0)
        end
        if x > toX or y > toY then x, y, toX, toY = toX, toY, x, y end
        while x < toX do
            cell(x, y).right, cell(x + 1, y).left = true, true
            x = x + 1
        end
        while y < toY do
            cell(x, y).down, cell(x, y + 1).up = true, true
            y = y + 1
        end
    end
end

local function character(cell)
    local up, down, left, right = cell.up, cell.down, cell.left, cell.right
    -- Loose ends go on to the edge
    if left and not (up or down) then right = true end
    if up and not (left or right) then down = true end
    if down and not (left or right) then up = true end
    return string.char(128 + CENTER + (up and UP or 0) + (right and RIGHT or 0) + (down and DOWN or 0))
end

-- Adds the pipe to a tab or frame. Change the color with its foreground
function module.add(parent, item)
    local lines = item.points
    if type(lines) ~= "table" or type(lines[1]) ~= "table" then error("Pipe without points", 0) end
    if type(lines[1][1]) ~= "table" then lines = { lines } end

    local cells = {}
    for _, line in ipairs(lines) do addLine(cells, line) end

    local left, top, right, bottom = math.huge, math.huge, -math.huge, -math.huge
    local parts = {}
    for y, row in pairs(cells) do
        for x, cell in pairs(row) do
            left, top, right, bottom = math.min(left, x), math.min(top, y), math.max(right, x), math.max(bottom, y)
            parts[#parts + 1] = { x, y, character(cell) }
        end
    end

    return parent:addCanvas({
        x = left, y = top, width = right - left + 1, height = bottom - top + 1,
        background = false, foreground = colors[item.foreground] or colors.white,
        draw = function(self, buffer)
            for _, part in ipairs(parts) do
                buffer:blit(part[1] - left + 1, part[2] - top + 1, part[3], self.foreground, nil)
            end
        end,
    })
end

return module
