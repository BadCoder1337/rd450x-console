-- stream.lua — shares one BMC video stream between viewers via a bounded ring
-- of compressed ASPEED frames (clean-room port of internal/kvm/video.go, minus
-- the server-side decoder: this router build does browser-only decoding).
--
-- ASPEED is stateful, so a viewer must start from frame zero; the history lets a
-- late viewer replay from the start or fail fast once the initial frames expire.
local M = {}

local Stream = {}
Stream.__index = Stream

function M.new(maxFrames, maxBytes)
  return setmetatable({
    maxFrames = maxFrames or 128,
    maxBytes  = maxBytes or (12 * 1024 * 1024),
    history   = {}, -- ring buffer of { w=, h=, data= }
    first     = 0,  -- index of oldest retained frame
    last      = 0,  -- one past the newest frame (total frames ever published)
    bytes     = 0,
    epoch     = 0,
  }, Stream)
end

-- publish appends a compressed frame (bytes are copied), evicting the oldest
-- when the ring exceeds maxFrames or maxBytes. Returns nothing.
function Stream:publish(w, h, data)
  while (self.last - self.first >= self.maxFrames)
    or (self.bytes + #data > self.maxBytes and self.first < self.last) do
    local idx = self.first % self.maxFrames
    self.bytes = self.bytes - #(self.history[idx] and self.history[idx].data or "")
    self.history[idx] = nil
    self.first = self.first + 1
  end
  self.history[self.last % self.maxFrames] = { w = w, h = h, data = data }
  self.last = self.last + 1
  self.bytes = self.bytes + #data
end

-- reset clears the history and bumps the epoch so viewers know to re-sync.
function Stream:reset()
  self.history = {}
  self.first, self.last, self.bytes = 0, 0, 0
  self.epoch = self.epoch + 1
end

-- nextBatch returns a batch of frames starting at cursor, or nil if no frame is
-- available at that position yet. It advances cursor past the returned frames.
-- On a reset it rewinds cursor to 0 and returns the epoch so callers detect it.
-- Returns (batch, cursor, epoch) where batch = { w=, h=, reset=, frames={} }.
function Stream:nextBatch(cursor, maxFrames, maxPayload)
  maxFrames  = maxFrames or 8
  maxPayload = maxPayload or (8 * 1024 * 1024 + 4)

  if cursor < self.first then
    return nil, 0, self.epoch -- fell behind; caller re-syncs from zero
  end
  if cursor >= self.last then
    return nil, cursor, self.epoch -- nothing new
  end

  local f0 = self.history[cursor % self.maxFrames]
  local batch = {
    w = f0.w, h = f0.h,
    reset = (cursor == 0),
    frames = {},
  }
  local size = 0
  while cursor < self.last and #batch.frames < maxFrames do
    local f = self.history[cursor % self.maxFrames]
    if f.w ~= batch.w or f.h ~= batch.h or size + 4 + #f.data > maxPayload then
      break
    end
    batch.frames[#batch.frames + 1] = f.data
    size = size + 4 + #f.data
    cursor = cursor + 1
  end
  return batch, cursor, self.epoch
end

return M
