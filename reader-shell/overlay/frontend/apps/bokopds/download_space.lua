local util = require("util")
local STORAGE_RESERVE = 64 * 1024 * 1024

return function(directory)
    return (util.diskUsage(directory).available or 0) - STORAGE_RESERVE
end
