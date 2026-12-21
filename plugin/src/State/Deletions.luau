--!strict

-- Hide deleted items until a fresh server response confirms what is there.
-- Reset these markers when the account or session changes.
local Deletions = {}

export type Marker = {
	id: string,
	listId: string,
	epoch: number,
	pending: boolean,
	revision: number?,
	acknowledgedAt: number?,
}

function Deletions.new()
	local epoch = -1
	local clock = 0
	local markers: { [string]: Marker } = {}
	local revisions: { [string]: number } = {}
	local self = {}
	local function ensure(current: number)
		if epoch ~= current then
			epoch = current
			clock = 0
			table.clear(markers)
			table.clear(revisions)
		end
	end
	function self.begin(id: string, listId: string, current: number): Marker
		ensure(current)
		local marker = { id = id, listId = listId, epoch = current, pending = true } :: Marker
		markers[id] = marker
		return marker
	end
	function self.readStarted(current: number): number
		ensure(current)
		clock += 1
		return clock
	end
	function self.acknowledge(marker: Marker, revision: number?, current: number)
		if marker.epoch ~= current then
			return
		end
		ensure(current)
		if markers[marker.id] ~= marker then
			return
		end
		clock += 1
		marker.pending, marker.acknowledgedAt = false, clock
		marker.revision = revision
		if revision then
			revisions[marker.listId] = math.max(revisions[marker.listId] or 0, revision)
		end
	end
	function self.reject(marker: Marker, current: number): boolean
		if marker.epoch ~= current then
			return false
		end
		ensure(current)
		if markers[marker.id] ~= marker then
			return false
		end
		markers[marker.id] = nil
		return true
	end
	function self.clear(id: string, current: number)
		ensure(current)
		markers[id] = nil
	end
	function self.hidden(id: string, listId: string, current: number): boolean
		ensure(current)
		local marker = markers[id]
		return marker ~= nil and marker.listId == listId
	end
	function self.observe(listId: string, revision: number, current: number, readStarted: number?): boolean
		ensure(current)
		if revision < 0 or revision >= math.huge or revision ~= math.floor(revision) then
			return false
		end
		if revision < (revisions[listId] or 0) then
			return false
		end
		revisions[listId] = revision
		for id, marker in markers do
			if marker.listId == listId and not marker.pending then
				local authoritative = if marker.revision
					then revision >= marker.revision
					else readStarted ~= nil and marker.acknowledgedAt ~= nil and readStarted > marker.acknowledgedAt
				if authoritative then
					markers[id] = nil
				end
			end
		end
		return true
	end
	return self
end

return Deletions
