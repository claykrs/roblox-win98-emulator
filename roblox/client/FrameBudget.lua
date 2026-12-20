--!nonstrict
-- FrameBudget.lua -- how long the emulator may run in each frame.
--
-- The engine does not report how much of a frame is left, only how long the
-- last one took. So the budget grows while frames arrive on time and is cut when
-- one is late. After a cut it returns quickly to just below the value that was
-- too much and only creeps past it, so probing costs a late frame every few
-- seconds instead of constantly.

const FrameBudget = {}
FrameBudget.__index = FrameBudget

const LATE = 1.2 -- a frame this many times the period is late
const HITCH_SECONDS = 0.25 -- loading or a minimised window, not our doing
const CUT = 0.8
const GROW_SECONDS = 0.0002
const PROBE_SECONDS = 0.00001
const FLOOR_FRAMES = 30
const RETRY_FRAMES = 900

export type Options = {
	targetFps: number?,
	minBudget: number?,
	maxBudget: number?,
}

function FrameBudget.new(options: Options?)
	const cfg = options or {}
	const goal = 1 / (cfg.targetFps or 60)
	const floor = cfg.minBudget or 0.004
	return setmetatable({
		Goal = goal,
		Period = goal,
		Min = floor,
		Max = math.max(floor, cfg.maxBudget or 0.85 * goal),
		Fixed = cfg.maxBudget ~= nil,
		Budget = floor,
		_ceiling = math.huge,
		_floorFrames = 0,
		_slowFrames = 0,
	}, FrameBudget)
end

-- Call once per frame with the time since the previous one; returns the budget
-- in seconds for this frame.
function FrameBudget:Step(dt: number): number
	if dt > HITCH_SECONDS then
		return self.Budget
	end
	if dt > self.Period * LATE then
		if self.Budget > self.Min then
			self._ceiling = self.Budget * 0.95
			self.Budget = math.max(self.Min, self.Budget * CUT)
			self._floorFrames = 0
		else
			-- Already at the minimum: the display or the rest of the game is
			-- slower than the goal, and starving the guest does not help.
			self._floorFrames += 1
			if self._floorFrames >= FLOOR_FRAMES then
				self:_setPeriod(dt)
			end
		end
	else
		self._floorFrames = 0
		const step = if self.Budget < self._ceiling then GROW_SECONDS else PROBE_SECONDS
		self.Budget = math.min(self:_limit(), self.Budget + step)
	end
	if self.Period > self.Goal then
		-- Check now and then whether the goal can be met again.
		self._slowFrames += 1
		if self._slowFrames >= RETRY_FRAMES then
			self:_setPeriod(self.Goal)
			self.Budget = self.Min
		end
	end
	return self.Budget
end

function FrameBudget:_limit(): number
	return if self.Fixed then self.Max else self.Max * self.Period / self.Goal
end

function FrameBudget:_setPeriod(period: number)
	self.Period = period
	self._ceiling = math.huge
	self._floorFrames = 0
	self._slowFrames = 0
end

return FrameBudget
