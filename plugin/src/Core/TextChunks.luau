local TextChunks = {}

function TextChunks.split(text: string): { string }
	local chunks = {}
	local first = 1
	while first <= #text do
		local nextByte = math.min(first + 100000, #text + 1)
		if nextByte <= #text then
			while nextByte > first do
				local byte = string.byte(text, nextByte)
				if byte < 128 or byte >= 192 then
					break
				end
				nextByte -= 1
			end
		end
		if nextByte == first then
			nextByte = math.min(first + 100000, #text + 1)
		end
		table.insert(chunks, string.sub(text, first, nextByte - 1))
		first = nextByte
	end
	if #chunks == 0 then
		table.insert(chunks, "")
	end
	return chunks
end

return TextChunks
