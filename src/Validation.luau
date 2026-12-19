--!strict

local Validation = {}

function Validation.CheckId(id: string)
	assert(
		type(id) == "string" and #id > 0 and #id <= 48 and id:match("^[%w_%-]+$"),
		"invalid key or transaction ID"
	)
end

function Validation.Copy(value: any, depth: number?, budget: { Remaining: number }?): any
	local kind = type(value)
	if budget then
		budget.Remaining -= if kind == "string" then #value + 4 else 24
		assert(budget.Remaining >= 0, "message too large")
	end
	if kind == "string" then
		assert(utf8.len(value), "invalid UTF-8")
	elseif kind == "number" then
		assert(math.abs(value) < math.huge, "non-finite number")
	elseif kind == "table" then
		assert((depth or 0) < 64 and getmetatable(value) == nil, "nested too deeply, cyclic or metatable")
		local result: { [any]: any } = {}
		local count, maxIndex = 0, 0
		for key, entry in pairs(value) do
			count += 1
			if type(key) == "number" then
				assert(key >= 1 and key % 1 == 0, "invalid array index")
				maxIndex = math.max(maxIndex, key)
			else
				assert(type(key) == "string" and utf8.len(key), "invalid field")
				if budget then
					budget.Remaining -= #key + 4
				end
			end
			result[key] = Validation.Copy(entry, (depth or 0) + 1, budget)
		end
		if maxIndex > 0 then
			assert(maxIndex == count, "mixed or sparse array")
			for i = 1, count do
				assert(result[i] ~= nil, "mixed or sparse array")
			end
		end
		return result
	else
		assert(kind == "boolean", "unsupported data type")
	end
	return value
end

function Validation.Keys(keys: { string }): { string }
	assert(type(keys) == "table" and #keys > 0, "expected at least one profile")
	local ordered = {}
	local seen = {}
	for index, key in pairs(keys) do
		assert(
			type(index) == "number" and index >= 1 and index <= #keys and index % 1 == 0,
			"expected an array"
		)
		Validation.CheckId(key)
		assert(not seen[key], "duplicate profile")
		seen[key] = true
		table.insert(ordered, key)
	end
	assert(#ordered == #keys, "sparse keys")
	table.sort(ordered)
	return ordered
end

return Validation
