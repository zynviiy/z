-- vLoader 1.1.0 standalone. One file: no loadstring, Marketplace asset or in-game module needed.
-- Returns the vLoader API (also stored in shared.vLoader). See README.md.
local realRequire = require
local defs = {}

-- ======================================================================
-- vLoader module: init
-- ======================================================================
defs[""] = function(script, require)
	local Loader = require(script.Core.Loader)
	local Document = require(script.Core.Document)
	local PropertyParser = require(script.Serialization.PropertyParser)
	local TypeDecoder = require(script.Binary.TypeDecoder)
	local VERSION = "1.1.0"
	local vLoader = {}
	function vLoader.load(data, options)
		return Loader.load(data, options)
	end
	function vLoader.parse(data, options)
		return Loader.parse(data, options)
	end
	function vLoader.validate(data, options)
		return Loader.validate(data, options)
	end
	function vLoader.loadXML(xml, options)
		return Loader.load(xml, options, "xml")
	end
	function vLoader.loadBinary(binary, options)
		return Loader.load(binary, options, "binary")
	end
	function vLoader.parseXML(xml, options)
		return Loader.parse(xml, options, "xml")
	end
	function vLoader.parseBinary(binary, options)
		return Loader.parse(binary, options, "binary")
	end
	function vLoader.detectFormat(data)
		return Document.detect(data)
	end
	function vLoader.getVersion(): string
		return VERSION
	end
	function vLoader.createRegistry()
		return PropertyParser.createRegistry()
	end
	function vLoader.createBinaryRegistry()
		return TypeDecoder.createRegistry()
	end
	vLoader.TypeRegistry = require(script.Properties.TypeRegistry)
	vLoader.PropertyMap = require(script.Properties.PropertyMap)
	vLoader.Diagnostics = require(script.Utilities.Diagnostics)
	return vLoader
end

-- ======================================================================
-- vLoader module: Binary/ChunkReader
-- ======================================================================
defs["Binary/ChunkReader"] = function(script, require)
	local Reader = require(script.Parent.Reader)
	local Compression = require(script.Parent.Compression)
	local ChunkReader = {}
	ChunkReader.__index = ChunkReader
	local MAGIC = "<roblox!"
	local SIGNATURE = "\137\255\13\10\26\10"
	local HEADER_SIZE = 32
	local CHUNK_HEADER_SIZE = 16
	local END_MAGIC = "</roblox>"
	function ChunkReader.hasMagic(data: string): boolean
		return string.sub(data, 1, #MAGIC) == MAGIC
	end
	function ChunkReader.printable(name: string): string
		return (
			string.gsub(name, "[^%w_ %-]", function(char)
				return string.format("\\x%02X", string.byte(char))
			end)
		)
	end
	local function issue(self, severity: string, category: string, message: string)
		table.insert(self.Issues, { Severity = severity, Category = category, Message = message })
	end
	function ChunkReader.new(buf: buffer, limits)
		local length = buffer.len(buf)
		if length < HEADER_SIZE then
			Reader.raise(
				"InvalidHeader",
				string.format("not an RBXM file: %d bytes is too small for the %d byte header", length, HEADER_SIZE)
			)
		end
		local reader = Reader.new(buf, 0, length, "file header", limits.MaxStringSize)
		local self = setmetatable({
			Issues = {},
			Chunks = {},
			_reader = reader,
			_limits = limits,
			_count = 0,
			_decompressed = 0,
			_done = false,
		}, ChunkReader)
		if reader:bytes(#MAGIC) ~= MAGIC then
			Reader.raise("InvalidHeader", "not an RBXM file: bad magic number (expected '<roblox!')")
		end
		if reader:bytes(#SIGNATURE) ~= SIGNATURE then
			Reader.raise(
				"InvalidHeader",
				"invalid RBXM header: bad signature bytes (the file was probably corrupted or transferred in text mode)"
			)
		end
		local version = reader:u16("version")
		if version ~= 0 then
			Reader.raise(
				"UnsupportedVersion",
				string.format("unsupported RBXM version %d (only version 0 is supported)", version)
			)
		end
		local classCount = reader:i32("class count")
		local instanceCount = reader:i32("instance count")
		if classCount < 0 then
			Reader.raise("InvalidHeader", "invalid RBXM header: negative class count " .. classCount)
		end
		if instanceCount < 0 then
			Reader.raise("InvalidHeader", "invalid RBXM header: negative instance count " .. instanceCount)
		end
		if instanceCount > limits.MaxInstances then
			Reader.raise(
				"LimitExceeded",
				string.format(
					"header declares %d instances, which exceeds the limit of %d",
					instanceCount,
					limits.MaxInstances
				)
			)
		end
		if classCount > limits.MaxChunks then
			Reader.raise(
				"LimitExceeded",
				string.format(
					"header declares %d classes, which exceeds the chunk limit of %d",
					classCount,
					limits.MaxChunks
				)
			)
		end
		local reserved = reader:bytes(8, "reserved header bytes")
		if reserved ~= string.rep("\0", 8) then
			issue(self, "Warning", "InvalidHeader", "reserved header bytes are not zero")
		end
		self.Header = { Version = version, ClassCount = classCount, InstanceCount = instanceCount }
		return self
	end
	function ChunkReader:next()
		if self._done then
			return nil
		end
		local reader, limits = self._reader, self._limits
		if reader:isAtEnd() then
			Reader.raise("Truncated", "file ended before the END chunk (the file is truncated)")
		end
		self._count += 1
		if self._count > limits.MaxChunks then
			Reader.raise("LimitExceeded", string.format("file has more than %d chunks", limits.MaxChunks))
		end
		local offset = reader:position()
		if reader:remaining() < CHUNK_HEADER_SIZE then
			Reader.raise(
				"Truncated",
				string.format(
					"truncated chunk header at offset %d (%d bytes remain, %d needed)",
					offset,
					reader:remaining(),
					CHUNK_HEADER_SIZE
				)
			)
		end
		local rawName = reader:bytes(4)
		local name = string.gsub(rawName, "\0+$", "")
		local shown = ChunkReader.printable(name)
		local compressedLength = reader:u32()
		local uncompressedLength = reader:u32()
		local reserved = reader:u32()
		if reserved ~= 0 then
			issue(self, "Warning", "InvalidChunk", string.format("chunk '%s' has a non-zero reserved field", shown))
		end
		if uncompressedLength > limits.MaxChunkSize then
			Reader.raise(
				"LimitExceeded",
				string.format(
					"chunk '%s' declares %d bytes, which exceeds the chunk size limit of %d",
					shown,
					uncompressedLength,
					limits.MaxChunkSize
				)
			)
		end
		self._decompressed += uncompressedLength
		if self._decompressed > limits.MaxDecompressedSize then
			Reader.raise(
				"LimitExceeded",
				string.format(
					"chunks declare more than %d bytes in total after decompression",
					limits.MaxDecompressedSize
				)
			)
		end
		local stored = compressedLength == 0 and uncompressedLength or compressedLength
		if stored > reader:remaining() then
			Reader.raise(
				"InvalidChunk",
				string.format(
					"invalid length in chunk '%s': it declares %d bytes of data but only %d remain in the file",
					shown,
					stored,
					reader:remaining()
				)
			)
		end
		local data, method
		if compressedLength == 0 then
			method = "none"
			data = reader:slice(uncompressedLength, shown .. " chunk")
		else
			if name == "END" then
				Reader.raise("InvalidChunk", "the END chunk must not be compressed")
			end
			local start = reader:absolutePosition()
			local isZstd = Compression.isZstd(reader:buffer(), start, compressedLength)
			local out, err, category =
				Compression.decompress(reader:buffer(), start, compressedLength, uncompressedLength)
			reader:skip(compressedLength)
			if not out then
				Reader.raise(
					category or "Decompression",
					string.format("chunk '%s': %s", shown, err or "decompression failed")
				)
			end
			method = isZstd and "zstd" or "lz4"
			data = Reader.new(out, 0, uncompressedLength, shown .. " chunk", limits.MaxStringSize)
		end
		local chunk = {
			Name = name,
			Data = data,
			Compression = method,
			CompressedLength = compressedLength,
			UncompressedLength = uncompressedLength,
			Offset = offset,
		}
		table.insert(self.Chunks, {
			Name = name,
			Compression = method,
			CompressedLength = compressedLength,
			UncompressedLength = uncompressedLength,
			Offset = offset,
		})
		if name == "END" then
			self._done = true
			if data:bytes(data:length()) ~= END_MAGIC then
				Reader.raise("InvalidChunk", "the END chunk does not contain '</roblox>'")
			end
			if not reader:isAtEnd() then
				issue(
					self,
					"Warning",
					"TrailingData",
					string.format("%d byte(s) after the END chunk were ignored", reader:remaining())
				)
			end
			data:seek(0)
		end
		return chunk
	end
	return ChunkReader
end

-- ======================================================================
-- vLoader module: Binary/Compression
-- ======================================================================
defs["Binary/Compression"] = function(script, require)
	local Compression = {}
	local MAX_RATIO = 256
	local RATIO_SLACK = 64
	function Compression.isZstd(src: buffer, start: number, length: number): boolean
		return length >= 4
			and buffer.readu8(src, start) == 0x28
			and buffer.readu8(src, start + 1) == 0xB5
			and buffer.readu8(src, start + 2) == 0x2F
			and buffer.readu8(src, start + 3) == 0xFD
	end
	function Compression.lz4(src: buffer, start: number, length: number, expectedSize: number): (buffer?, string?)
		if expectedSize > length * MAX_RATIO + RATIO_SLACK then
			return nil,
				string.format(
					"declared size %d is implausible for %d compressed bytes (LZ4 cannot expand that much)",
					expectedSize,
					length
				)
		end
		local out = buffer.create(expectedSize)
		local ip, iend = start, start + length
		local op = 0
		while true do
			if ip >= iend then
				return nil, "compressed data ended before the final literal sequence"
			end
			local token = buffer.readu8(src, ip)
			ip += 1
			local literals = bit32.rshift(token, 4)
			if literals == 15 then
				repeat
					if ip >= iend then
						return nil, "truncated literal length"
					end
					local extra = buffer.readu8(src, ip)
					ip += 1
					literals += extra
					if literals > expectedSize then
						return nil, "literal length exceeds the declared size"
					end
				until extra ~= 255
			end
			if literals > iend - ip then
				return nil, "literal run extends past the end of the compressed data"
			end
			if literals > expectedSize - op then
				return nil, "output exceeds the declared size"
			end
			if literals > 0 then
				buffer.copy(out, op, src, ip, literals)
				ip += literals
				op += literals
			end
			if ip == iend then
				break -- the last sequence holds only literals
			end
			if iend - ip < 2 then
				return nil, "truncated match offset"
			end
			local offset = buffer.readu16(src, ip)
			ip += 2
			if offset == 0 then
				return nil, "invalid match offset 0"
			end
			if offset > op then
				return nil, "match offset points before the start of the output"
			end
			local matchLength = bit32.band(token, 15)
			if matchLength == 15 then
				repeat
					if ip >= iend then
						return nil, "truncated match length"
					end
					local extra = buffer.readu8(src, ip)
					ip += 1
					matchLength += extra
					if matchLength > expectedSize then
						return nil, "match length exceeds the declared size"
					end
				until extra ~= 255
			end
			matchLength += 4
			if matchLength > expectedSize - op then
				return nil, "output exceeds the declared size"
			end
			local from = op - offset
			local remaining = matchLength
			while remaining > 0 do
				local piece = math.min(remaining, op - from)
				buffer.copy(out, op, out, from, piece)
				op += piece
				remaining -= piece
			end
		end
		if op ~= expectedSize then
			return nil, string.format("size mismatch: declared %d bytes but the data expands to %d", expectedSize, op)
		end
		return out, nil
	end
	function Compression.decompress(
		src: buffer,
		start: number,
		length: number,
		expectedSize: number
	): (buffer?, string?, string?)
		if Compression.isZstd(src, start, length) then
			return nil, "chunk is ZSTD compressed; only LZ4 is supported by this loader", "UnsupportedCompression"
		end
		local out, err = Compression.lz4(src, start, length, expectedSize)
		if not out then
			return nil, err, "Decompression"
		end
		return out, nil, nil
	end
	return Compression
end

-- ======================================================================
-- vLoader module: Binary/Document
-- ======================================================================
defs["Binary/Document"] = function(script, require)
	local Reader = require(script.Parent.Reader)
	local Parser = require(script.Parent.Parser)
	local TypeDecoder = require(script.Parent.TypeDecoder)
	local BinaryDocument = {}
	local function issue(issues, severity: string, category: string, message: string)
		table.insert(issues, { Severity = severity, Category = category, Message = message })
	end
	local function materialize(item)
		local columns = rawget(item, "_columns")
		local index = rawget(item, "_index")
		if columns == nil then
			return {}
		end
		local list = table.create(#columns.Columns)
		for i, column in ipairs(columns.Columns) do
			local record
			if column.Broken then
				record = setmetatable({}, column.Meta) -- Error / Unsupported come from the column
			else
				local value = column.Values[index]
				local failure = column.Errors and column.Errors[index]
				if failure then
					record = setmetatable({ Error = failure, Category = "InvalidValue" }, column.Meta)
				elseif value == nil then
					record = setmetatable({ Error = "the decoder produced no value" }, column.Meta)
				else
					record = setmetatable({ Value = value }, column.Meta)
					if value == "" and column.IsString then
						record.Empty = true
					end
				end
			end
			list[i] = record
		end
		return list
	end
	local ItemMT = {
		__index = function(item, key)
			if key == "Properties" then
				local list = materialize(item)
				rawset(item, "Properties", list)
				return list
			end
			return nil
		end,
	}
	local function build(raw, limits)
		local issues = raw.Issues
		local classes = {}
		for _, column in ipairs(raw.Columns) do
			local class = classes[column.ClassId]
			if class == nil then
				class = { Columns = {} }
				classes[column.ClassId] = class
			end
			local fields = {
				Name = column.Name,
				Type = column.TypeName or TypeDecoder.hex(column.TypeId),
				TypeId = column.TypeId,
				Category = column.Category,
				Unsupported = column.Unsupported,
				Error = column.Error,
			}
			table.insert(class.Columns, {
				Values = column.Values,
				Errors = column.Errors,
				IsString = column.TypeId == 0x01,
				Meta = { __index = fields },
				Broken = column.Unsupported ~= nil or column.Error ~= nil,
			})
		end
		local byReferent = {}
		local idOf = {} -- item -> numeric referent
		local all = table.create(raw.TotalInstances)
		for _, classId in ipairs(raw.ClassOrder) do
			local class = raw.Classes[classId]
			local columns = classes[classId]
			for index, referent in ipairs(class.Referents) do
				local item = setmetatable({
					Class = class.Name,
					Referent = TypeDecoder.referentName(referent),
					Children = {},
					IsService = class.IsService,
					_columns = columns,
					_index = index,
				}, ItemMT)
				byReferent[referent] = item
				idOf[item] = referent
				table.insert(all, item)
			end
		end
		local roots = {}
		local hasParent = {}
		local parents = raw.Parents
		if parents then
			for entry = 1, #parents.Children do
				local childReferent, parentReferent = parents.Children[entry], parents.Parents[entry]
				local child = byReferent[childReferent]
				if child == nil then
					issue(
						issues,
						"Error",
						"InvalidReferent",
						string.format(
							"PRNT entry %d refers to unknown child referent %d (entry ignored)",
							entry,
							childReferent
						)
					)
				else
					if hasParent[childReferent] then
						issue(
							issues,
							"Error",
							"DuplicateParent",
							string.format(
								"%s has more than one parent entry; the earlier one was overridden",
								child.Referent
							)
						)
						local previous = hasParent[childReferent]
						local list = previous == true and roots or previous.Children
						for i = #list, 1, -1 do
							if list[i] == child then
								table.remove(list, i)
								break
							end
						end
					end
					if parentReferent == -1 then
						table.insert(roots, child)
						hasParent[childReferent] = true
					else
						local parent = byReferent[parentReferent]
						if parent == nil then
							issue(
								issues,
								"Error",
								"MissingParent",
								string.format(
									"%s refers to unknown parent referent %d; it is treated as a root",
									child.Referent,
									parentReferent
								)
							)
							table.insert(roots, child)
							hasParent[childReferent] = true
						else
							table.insert(parent.Children, child)
							hasParent[childReferent] = parent
						end
					end
				end
			end
		end
		for _, item in ipairs(all) do
			if not hasParent[idOf[item]] then
				table.insert(roots, item)
				if parents then
					issue(
						issues,
						"Error",
						"MissingParent",
						string.format("%s has no PRNT entry; it is treated as a root", item.Referent)
					)
				end
			end
		end
		local visited = 0
		local reachable = {}
		local stackItems, stackDepths = {}, {}
		local top = 0
		for i = #roots, 1, -1 do
			top += 1
			stackItems[top], stackDepths[top] = roots[i], 1
		end
		while top > 0 do
			local item, depth = stackItems[top], stackDepths[top]
			stackItems[top], stackDepths[top] = nil, nil
			top -= 1
			visited += 1
			reachable[item] = true
			if depth > limits.MaxDepth then
				Reader.raise(
					"LimitExceeded",
					string.format("instance hierarchy is deeper than %d levels", limits.MaxDepth)
				)
			end
			local children = item.Children
			for i = #children, 1, -1 do
				top += 1
				stackItems[top], stackDepths[top] = children[i], depth + 1
			end
		end
		if visited < #all then
			local firstLost
			for _, item in ipairs(all) do
				if not reachable[item] then
					firstLost = item
					break
				end
			end
			issue(
				issues,
				"Error",
				"HierarchyCycle",
				string.format(
					"%d instance(s) form a parent cycle and cannot be reached from any root; they were not loaded (first: %s)",
					#all - visited,
					firstLost and firstLost.Referent or "?"
				)
			)
		end
		local sharedValues = {}
		if raw.SharedStrings then
			for index, value in ipairs(raw.SharedStrings) do
				sharedValues[tostring(index - 1)] = value
			end
		end
		return {
			Format = "binary",
			Version = tostring(raw.Header.Version),
			Items = roots,
			ItemCount = #all,
			SharedStrings = { Values = sharedValues, Errors = {} },
			Issues = issues,
			Header = raw.Header,
			Metadata = raw.Metadata and raw.Metadata.Entries or {},
			Chunks = raw.Chunks,
			UnknownChunks = raw.UnknownChunks,
		}
	end
	function BinaryDocument.read(data, limits, registry)
		local raw, err, category = Parser.read(data, limits, registry)
		if not raw then
			return nil, err, category
		end
		local ok, result = pcall(build, raw, limits)
		if ok then
			return result, nil, nil
		end
		if Reader.isError(result) then
			return nil, result.Message, result.Category
		end
		error(result, 0)
	end
	return BinaryDocument
end

-- ======================================================================
-- vLoader module: Binary/Parser
-- ======================================================================
defs["Binary/Parser"] = function(script, require)
	local Reader = require(script.Parent.Reader)
	local ChunkReader = require(script.Parent.ChunkReader)
	local TypeDecoder = require(script.Parent.TypeDecoder)
	local Parser = {}
	local function addIssue(raw, severity: string, category: string, message: string)
		table.insert(raw.Issues, { Severity = severity, Category = category, Message = message })
	end
	local function warnTrailing(raw, chunk, reader)
		if not reader:isAtEnd() then
			addIssue(
				raw,
				"Warning",
				"TrailingData",
				string.format("%s chunk has %d unread trailing byte(s)", chunk.Name, reader:remaining())
			)
		end
	end
	local function recoverable(raw, chunk, decode)
		local ok, err = pcall(decode)
		if ok then
			return
		end
		if Reader.isError(err) then
			addIssue(
				raw,
				"Error",
				"MalformedChunk",
				string.format("%s chunk is malformed and was ignored: %s", chunk.Name, err.Message)
			)
			return
		end
		error(err, 0)
	end
	local function decodeMeta(raw, chunk)
		if raw.Metadata ~= nil then
			addIssue(raw, "Error", "DuplicateChunk", "file has more than one META chunk; the later one was ignored")
			return
		end
		recoverable(raw, chunk, function()
			local reader = chunk.Data
			local count = reader:u32("entry count")
			reader:need(count * 8, "entries")
			local entries, map = {}, {}
			for i = 1, count do
				local key = reader:string("metadata key")
				local value = reader:string("metadata value")
				entries[i] = { Key = key, Value = value }
				map[key] = value
			end
			warnTrailing(raw, chunk, reader)
			raw.Metadata = { Entries = entries, Map = map }
		end)
	end
	local function decodeSharedStrings(raw, chunk)
		if raw.SharedStrings ~= nil then
			addIssue(raw, "Error", "DuplicateChunk", "file has more than one SSTR chunk; the later one was ignored")
			return
		end
		recoverable(raw, chunk, function()
			local reader = chunk.Data
			local version = reader:u32("version")
			if version ~= 0 then
				Reader.raise("UnsupportedVersion", string.format("unsupported SSTR version %d", version))
			end
			local count = reader:u32("string count")
			reader:need(count * 20, "shared strings") -- 16 byte hash + 4 byte length each
			local strings = table.create(count)
			for i = 1, count do
				reader:skip(16, "shared string hash") -- opaque MD5 of the data; not needed to load
				strings[i] = reader:string("shared string")
			end
			warnTrailing(raw, chunk, reader)
			raw.SharedStrings = strings
		end)
	end
	local function decodeInstances(raw, chunk, limits)
		local reader = chunk.Data
		local classId = reader:u32("class ID")
		local className = reader:string("class name")
		local format = reader:u8("object format")
		local count = reader:u32("instance count")
		if raw.Classes[classId] ~= nil then
			Reader.raise("InvalidClassId", string.format("INST chunk redefines class ID %d (%s)", classId, className))
		end
		if format ~= 0 and format ~= 1 then
			Reader.raise(
				"InvalidChunk",
				string.format("INST chunk for %s has unknown object format %d", className, format)
			)
		end
		raw.TotalInstances += count
		if raw.TotalInstances > limits.MaxInstances then
			Reader.raise("LimitExceeded", string.format("file defines more than %d instances", limits.MaxInstances))
		end
		local referents = reader:referents(count, "referents of " .. className)
		local isService = format == 1
		if isService then
			reader:need(count, "service markers")
			for _ = 1, count do
				if reader:u8() > 1 then
					addIssue(
						raw,
						"Warning",
						"InvalidChunk",
						string.format("INST chunk for %s has an invalid service marker", className)
					)
					break
				end
			end
		end
		warnTrailing(raw, chunk, reader)
		for _, referent in ipairs(referents) do
			if referent < 0 then
				Reader.raise(
					"InvalidReferent",
					string.format("INST chunk for %s defines invalid referent %d", className, referent)
				)
			end
			if raw.Seen[referent] then
				Reader.raise(
					"DuplicateReferent",
					string.format("referent %d is defined more than once (class %s)", referent, className)
				)
			end
			raw.Seen[referent] = true
		end
		raw.Classes[classId] =
			{ Id = classId, Name = className, IsService = isService, Referents = referents, Count = count }
		table.insert(raw.ClassOrder, classId)
	end
	local function decodeProperty(raw, chunk, limits, registry)
		local reader = chunk.Data
		local classId = reader:u32("class ID")
		local class = raw.Classes[classId]
		if class == nil then
			addIssue(
				raw,
				"Error",
				"InvalidClassId",
				string.format("PROP chunk refers to class ID %d, which no INST chunk defines (chunk ignored)", classId)
			)
			return
		end
		local name = reader:string("property name")
		local typeId = reader:u8("property type")
		local key = tostring(classId) .. "\0" .. name
		if raw.ColumnIndex[key] then
			addIssue(
				raw,
				"Error",
				"DuplicateProperty",
				string.format(
					"class %s has more than one PROP chunk for '%s'; the later one was ignored",
					class.Name,
					name
				)
			)
			return
		end
		raw.ColumnIndex[key] = true
		raw.TotalProperties += class.Count
		if raw.TotalProperties > limits.MaxProperties then
			Reader.raise(
				"LimitExceeded",
				string.format("file defines more than %d property values", limits.MaxProperties)
			)
		end
		local entry = registry:get(typeId)
		local column = { ClassId = classId, Name = name, TypeId = typeId, TypeName = entry and entry.Name or nil }
		if entry == nil then
			column.Unsupported = string.format("unknown binary property type %s", TypeDecoder.hex(typeId))
			column.Category = "UnknownPropertyType"
		elseif entry.Decode == nil then
			column.Unsupported = entry.Unsupported
			column.Category = "UnsupportedType"
		else
			local ok, values, errors = pcall(entry.Decode, reader, class.Count)
			if ok then
				column.Values = values
				column.Errors = errors
				if not reader:isAtEnd() then
					addIssue(
						raw,
						"Warning",
						"TrailingData",
						string.format("PROP %s.%s has %d unread trailing byte(s)", class.Name, name, reader:remaining())
					)
				end
			elseif Reader.isError(values) then
				column.Error = string.format("malformed %s payload: %s", entry.Name, values.Message)
				column.Category = values.Category
			else
				error(values, 0)
			end
		end
		table.insert(raw.Columns, column)
	end
	local function decodeParents(raw, chunk)
		if raw.Parents ~= nil then
			addIssue(raw, "Error", "DuplicateChunk", "file has more than one PRNT chunk; the later one was ignored")
			return
		end
		local reader = chunk.Data
		local version = reader:u8("version")
		if version ~= 0 then
			Reader.raise("UnsupportedVersion", string.format("unsupported PRNT version %d", version))
		end
		local count = reader:u32("entry count")
		local children = reader:referents(count, "child referents")
		local parents = reader:referents(count, "parent referents")
		warnTrailing(raw, chunk, reader)
		raw.Parents = { Children = children, Parents = parents }
	end
	local function parse(data, limits, registry)
		if type(data) ~= "string" then
			Reader.raise("InvalidInput", "RBXM data must be a string, got " .. type(data))
		end
		if #data > limits.MaxInputSize then
			Reader.raise(
				"LimitExceeded",
				string.format("input is %d bytes, which exceeds the limit of %d", #data, limits.MaxInputSize)
			)
		end
		local chunks = ChunkReader.new(buffer.fromstring(data), limits)
		local raw = {
			Header = chunks.Header,
			Chunks = chunks.Chunks,
			Issues = chunks.Issues,
			Metadata = nil,
			SharedStrings = nil,
			Classes = {},
			ClassOrder = {},
			Columns = {},
			ColumnIndex = {},
			Parents = nil,
			UnknownChunks = {},
			Seen = {},
			TotalInstances = 0,
			TotalProperties = 0,
		}
		local chunk = chunks:next()
		while chunk do
			local name = chunk.Name
			if name == "META" then
				decodeMeta(raw, chunk)
			elseif name == "SSTR" then
				decodeSharedStrings(raw, chunk)
			elseif name == "INST" then
				decodeInstances(raw, chunk, limits)
			elseif name == "PROP" then
				decodeProperty(raw, chunk, limits, registry)
			elseif name == "PRNT" then
				decodeParents(raw, chunk)
			elseif name == "END" then
			else
				local shown = ChunkReader.printable(name)
				table.insert(raw.UnknownChunks, shown)
				if name == "SIGN" then
					addIssue(raw, "Warning", "UnsupportedChunk", "SIGN chunk (script signatures) is ignored")
				else
					addIssue(
						raw,
						"Warning",
						"UnsupportedChunk",
						string.format("unknown chunk '%s' (%d bytes) was skipped", shown, chunk.UncompressedLength)
					)
				end
			end
			chunk = chunks:next()
		end
		if #raw.ClassOrder ~= raw.Header.ClassCount then
			addIssue(
				raw,
				"Error",
				"HeaderMismatch",
				string.format(
					"header declares %d classes but the file defines %d",
					raw.Header.ClassCount,
					#raw.ClassOrder
				)
			)
		end
		if raw.TotalInstances ~= raw.Header.InstanceCount then
			addIssue(
				raw,
				"Error",
				"HeaderMismatch",
				string.format(
					"header declares %d instances but the file defines %d",
					raw.Header.InstanceCount,
					raw.TotalInstances
				)
			)
		end
		if raw.Parents == nil and raw.TotalInstances > 0 then
			addIssue(raw, "Error", "MissingChunk", "file has no PRNT chunk; every instance is treated as a root")
		end
		return raw
	end
	function Parser.read(data, limits, registry)
		local ok, result = pcall(parse, data, limits, registry or TypeDecoder.createRegistry())
		if ok then
			return result, nil, nil
		end
		if Reader.isError(result) then
			return nil, result.Message, result.Category
		end
		error(result, 0)
	end
	return Parser
end

-- ======================================================================
-- vLoader module: Binary/Reader
-- ======================================================================
defs["Binary/Reader"] = function(script, require)
	local Reader = {}
	Reader.__index = Reader
	type Reader = typeof(setmetatable(
		{} :: {
			_buf: buffer,
			_start: number,
			_pos: number,
			_limit: number,
			_label: string,
			_maxString: number,
		},
		Reader
	))
	local ERROR_MARK = "__vLoaderBinaryError"
	local ErrorMT = {}
	ErrorMT.__index = ErrorMT
	ErrorMT.__tostring = function(self)
		return self.Message
	end
	function Reader.newError(category: string, message: string)
		return setmetatable({ [ERROR_MARK] = true, Category = category, Message = message }, ErrorMT)
	end
	function Reader.isError(value: any): boolean
		return type(value) == "table" and rawget(value, ERROR_MARK) == true
	end
	function Reader.raise(category: string, message: string)
		error(Reader.newError(category, message), 0)
	end
	local scratch = buffer.create(8)
	function Reader.new(buf: buffer, start: number?, limit: number?, label: string?, maxString: number?): Reader
		local first = start or 0
		local last = limit or buffer.len(buf)
		assert(first >= 0 and last <= buffer.len(buf) and first <= last, "invalid reader bounds")
		return setmetatable({
			_buf = buf,
			_start = first,
			_pos = first,
			_limit = last,
			_label = label or "data",
			_maxString = maxString or math.huge,
		}, Reader)
	end
	function Reader.fromString(data: string, label: string?, maxString: number?): Reader
		return Reader.new(buffer.fromstring(data), nil, nil, label, maxString)
	end
	function Reader:label(): string
		return self._label
	end
	function Reader:position(): number
		return self._pos - self._start
	end
	function Reader:length(): number
		return self._limit - self._start
	end
	function Reader:remaining(): number
		return self._limit - self._pos
	end
	function Reader:isAtEnd(): boolean
		return self._pos >= self._limit
	end
	function Reader:buffer(): buffer
		return self._buf
	end
	function Reader:absolutePosition(): number
		return self._pos
	end
	local function truncated(self: Reader, needed: number, what: string?)
		Reader.raise(
			"Truncated",
			string.format(
				"%s: unexpected end of data%s (needed %d byte%s at offset %d, %d remaining)",
				self._label,
				what and (" while reading " .. what) or "",
				needed,
				needed == 1 and "" or "s",
				self._pos - self._start,
				self._limit - self._pos
			)
		)
	end
	function Reader:need(count: number, what: string?)
		if count < 0 or count ~= count or count > self._limit - self._pos then
			truncated(self, count, what)
		end
	end
	function Reader:skip(count: number, what: string?)
		self:need(count, what)
		self._pos += count
	end
	function Reader:seek(position: number)
		if position < 0 or position > self:length() then
			Reader.raise(
				"Truncated",
				string.format("%s: cannot seek to offset %d (length %d)", self._label, position, self:length())
			)
		end
		self._pos = self._start + position
	end
	function Reader:u8(what: string?): number
		if self._pos >= self._limit then
			truncated(self, 1, what)
		end
		local value = buffer.readu8(self._buf, self._pos)
		self._pos += 1
		return value
	end
	function Reader:u16(what: string?): number
		self:need(2, what)
		local value = buffer.readu16(self._buf, self._pos)
		self._pos += 2
		return value
	end
	function Reader:i16(what: string?): number
		self:need(2, what)
		local value = buffer.readi16(self._buf, self._pos)
		self._pos += 2
		return value
	end
	function Reader:u32(what: string?): number
		self:need(4, what)
		local value = buffer.readu32(self._buf, self._pos)
		self._pos += 4
		return value
	end
	function Reader:i32(what: string?): number
		self:need(4, what)
		local value = buffer.readi32(self._buf, self._pos)
		self._pos += 4
		return value
	end
	function Reader:f32(what: string?): number
		self:need(4, what)
		local value = buffer.readf32(self._buf, self._pos)
		self._pos += 4
		return value
	end
	function Reader:f64(what: string?): number
		self:need(8, what)
		local value = buffer.readf64(self._buf, self._pos)
		self._pos += 8
		return value
	end
	function Reader:bytes(count: number, what: string?): string
		self:need(count, what)
		local value = buffer.readstring(self._buf, self._pos, count)
		self._pos += count
		return value
	end
	function Reader:string(what: string?): string
		local length = self:u32(what and (what .. " length") or "string length")
		if length > self._maxString then
			Reader.raise(
				"LimitExceeded",
				string.format(
					"%s: string of %d bytes exceeds the limit of %d bytes",
					self._label,
					length,
					self._maxString
				)
			)
		end
		return self:bytes(length, what or "string")
	end
	function Reader:slice(count: number, label: string?): Reader
		self:need(count, "slice")
		local view = Reader.new(self._buf, self._pos, self._pos + count, label or self._label, self._maxString)
		self._pos += count
		return view
	end
	local function interleaved(self: Reader, count: number, width: number, what: string?): number
		local total = count * width
		self:need(total, what)
		local base = self._pos
		self._pos = base + total
		return base
	end
	function Reader:interleavedU32(count: number, what: string?): { number }
		local base = interleaved(self, count, 4, what)
		local buf = self._buf
		local out = table.create(count)
		for i = 0, count - 1 do
			out[i + 1] = buffer.readu8(buf, base + i) * 16777216
				+ buffer.readu8(buf, base + count + i) * 65536
				+ buffer.readu8(buf, base + 2 * count + i) * 256
				+ buffer.readu8(buf, base + 3 * count + i)
		end
		return out
	end
	function Reader:interleavedI32(count: number, what: string?): { number }
		local base = interleaved(self, count, 4, what)
		local buf = self._buf
		local out = table.create(count)
		for i = 0, count - 1 do
			local v = buffer.readu8(buf, base + i) * 16777216
				+ buffer.readu8(buf, base + count + i) * 65536
				+ buffer.readu8(buf, base + 2 * count + i) * 256
				+ buffer.readu8(buf, base + 3 * count + i)
			local half = bit32.rshift(v, 1)
			out[i + 1] = (v % 2 == 1) and (-half - 1) or half
		end
		return out
	end
	function Reader:referents(count: number, what: string?): { number }
		local values = self:interleavedI32(count, what or "referents")
		local last = 0
		for i = 1, count do
			last += values[i]
			values[i] = last
		end
		return values
	end
	function Reader:interleavedF32(count: number, what: string?): { number }
		local base = interleaved(self, count, 4, what)
		local buf = self._buf
		local out = table.create(count)
		for i = 0, count - 1 do
			local v = buffer.readu8(buf, base + i) * 16777216
				+ buffer.readu8(buf, base + count + i) * 65536
				+ buffer.readu8(buf, base + 2 * count + i) * 256
				+ buffer.readu8(buf, base + 3 * count + i)
			buffer.writeu32(scratch, 0, bit32.bor(bit32.rshift(v, 1), bit32.lshift(bit32.band(v, 1), 31)))
			out[i + 1] = buffer.readf32(scratch, 0)
		end
		return out
	end
	local TWO_POW_53 = 9007199254740992
	function Reader:interleavedI64(count: number, what: string?): ({ number }, { [number]: string }?)
		local base = interleaved(self, count, 8, what)
		local buf = self._buf
		local out = table.create(count)
		local errors: { [number]: string }? = nil
		for i = 0, count - 1 do
			local hi = buffer.readu8(buf, base + i) * 16777216
				+ buffer.readu8(buf, base + count + i) * 65536
				+ buffer.readu8(buf, base + 2 * count + i) * 256
				+ buffer.readu8(buf, base + 3 * count + i)
			local lo = buffer.readu8(buf, base + 4 * count + i) * 16777216
				+ buffer.readu8(buf, base + 5 * count + i) * 65536
				+ buffer.readu8(buf, base + 6 * count + i) * 256
				+ buffer.readu8(buf, base + 7 * count + i)
			local odd = lo % 2 == 1
			local hiHalf = bit32.rshift(hi, 1)
			local loHalf = bit32.bor(bit32.rshift(lo, 1), bit32.lshift(bit32.band(hi, 1), 31))
			local half = hiHalf * 4294967296 + loHalf
			if half >= TWO_POW_53 then
				errors = errors or {}
				errors[i + 1] = "64-bit integer is outside the range (+/-2^53) that Luau numbers represent exactly"
			else
				out[i + 1] = odd and (-half - 1) or half
			end
		end
		return out, errors
	end
	return Reader
end

-- ======================================================================
-- vLoader module: Binary/TypeDecoder
-- ======================================================================
defs["Binary/TypeDecoder"] = function(script, require)
	local Reader = require(script.Parent.Reader)
	local Values = require(script.Parent.Parent.Serialization.Values)
	local EnumParser = require(script.Parent.Parent.Serialization.EnumParser)
	local TypeRegistry = require(script.Parent.Parent.Properties.TypeRegistry)
	local TypeDecoder = {}
	function TypeDecoder.referentName(referent: number): string
		if referent == -1 then
			return "null"
		end
		return "RBX" .. tostring(referent)
	end
	function TypeDecoder.hex(id: number): string
		return string.format("0x%02X", id)
	end
	local Registry = {}
	Registry.__index = Registry
	function TypeDecoder.newRegistry()
		return setmetatable({ _entries = {} }, Registry)
	end
	function Registry:register(id: number, name: string, decode, overwrite: boolean?)
		assert(
			type(id) == "number" and id >= 0 and id <= 255 and id == math.floor(id),
			"type ID must be an integer 0-255"
		)
		assert(type(name) == "string" and name ~= "", "type name must be a non-empty string")
		assert(type(decode) == "function", "decoder must be a function")
		if self._entries[id] and not overwrite then
			error(
				("a decoder for type %s is already registered (pass overwrite = true to replace it)"):format(
					TypeDecoder.hex(id)
				),
				2
			)
		end
		self._entries[id] = { Id = id, Name = name, Decode = decode }
	end
	function Registry:registerUnsupported(id: number, name: string, reason: string, overwrite: boolean?)
		if self._entries[id] and not overwrite then
			error(
				("a decoder for type %s is already registered (pass overwrite = true to replace it)"):format(
					TypeDecoder.hex(id)
				),
				2
			)
		end
		self._entries[id] = {
			Id = id,
			Name = name,
			Unsupported = ("binary type '%s' (%s) is recognised but not decoded: %s"):format(
				name,
				TypeDecoder.hex(id),
				reason
			),
		}
	end
	function Registry:unregister(id: number)
		self._entries[id] = nil
	end
	function Registry:get(id: number)
		return self._entries[id]
	end
	function Registry:list()
		local ids = {}
		for id in pairs(self._entries) do
			table.insert(ids, id)
		end
		table.sort(ids)
		return ids
	end
	local function setError(errors, index: number, message: string)
		errors = errors or {}
		errors[index] = message
		return errors
	end
	local function collect(count: number, build)
		local values = table.create(count)
		local errors = nil
		for i = 1, count do
			local value, message = build(i)
			if value == nil then
				errors = setError(errors, i, message or "malformed value")
			else
				values[i] = value
			end
		end
		return values, errors
	end
	local function decodeBools(reader, count: number)
		reader:need(count, "bool values")
		local values = table.create(count)
		local errors = nil
		for i = 1, count do
			local byte = reader:u8()
			if byte == 0 then
				values[i] = false
			elseif byte == 1 then
				values[i] = true
			else
				errors = setError(errors, i, string.format("bool must be 0 or 1, got %d", byte))
			end
		end
		return values, errors
	end
	local CFRAME_ROTATIONS = {
		[0x02] = { 1, 0, 0, 0, 1, 0, 0, 0, 1 },
		[0x03] = { 1, 0, 0, 0, 0, -1, 0, 1, 0 },
		[0x05] = { 1, 0, 0, 0, -1, 0, 0, 0, -1 },
		[0x06] = { 1, 0, 0, 0, 0, 1, 0, -1, 0 },
		[0x07] = { 0, 1, 0, 1, 0, 0, 0, 0, -1 },
		[0x09] = { 0, 0, 1, 1, 0, 0, 0, 1, 0 },
		[0x0A] = { 0, -1, 0, 1, 0, 0, 0, 0, 1 },
		[0x0C] = { 0, 0, -1, 1, 0, 0, 0, -1, 0 },
		[0x0D] = { 0, 1, 0, 0, 0, 1, 1, 0, 0 },
		[0x0E] = { 0, 0, -1, 0, 1, 0, 1, 0, 0 },
		[0x10] = { 0, -1, 0, 0, 0, -1, 1, 0, 0 },
		[0x11] = { 0, 0, 1, 0, -1, 0, 1, 0, 0 },
		[0x14] = { -1, 0, 0, 0, 1, 0, 0, 0, -1 },
		[0x15] = { -1, 0, 0, 0, 0, 1, 0, 1, 0 },
		[0x17] = { -1, 0, 0, 0, -1, 0, 0, 0, 1 },
		[0x18] = { -1, 0, 0, 0, 0, -1, 0, -1, 0 },
		[0x19] = { 0, 1, 0, -1, 0, 0, 0, 0, 1 },
		[0x1B] = { 0, 0, -1, -1, 0, 0, 0, 1, 0 },
		[0x1C] = { 0, -1, 0, -1, 0, 0, 0, 0, -1 },
		[0x1E] = { 0, 0, 1, -1, 0, 0, 0, -1, 0 },
		[0x1F] = { 0, 1, 0, 0, 0, -1, -1, 0, 0 },
		[0x20] = { 0, 0, 1, 0, 1, 0, -1, 0, 0 },
		[0x22] = { 0, -1, 0, 0, 0, 1, -1, 0, 0 },
		[0x23] = { 0, 0, -1, 0, -1, 0, -1, 0, 0 },
	}
	local function decodeCFrames(reader, count: number)
		local rotations = table.create(count)
		local errors = nil
		reader:need(count, "CFrame rotation ids")
		for i = 1, count do
			local id = reader:u8("CFrame rotation id")
			if id == 0 then
				reader:need(36, "CFrame orientation")
				local matrix = table.create(9)
				for k = 1, 9 do
					matrix[k] = reader:f32()
				end
				rotations[i] = matrix
			else
				local matrix = CFRAME_ROTATIONS[id]
				if matrix then
					rotations[i] = matrix
				else
					errors = setError(errors, i, string.format("unknown CFrame rotation id %s", TypeDecoder.hex(id)))
				end
			end
		end
		local xs = reader:interleavedF32(count, "CFrame X positions")
		local ys = reader:interleavedF32(count, "CFrame Y positions")
		local zs = reader:interleavedF32(count, "CFrame Z positions")
		local values = table.create(count)
		for i = 1, count do
			local m = rotations[i]
			if m then
				local value, message =
					Values.cframeFromNumbers(xs[i], ys[i], zs[i], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8], m[9])
				if value == nil then
					errors = setError(errors, i, message)
				else
					values[i] = value
				end
			end
		end
		return values, errors
	end
	function TypeDecoder.createRegistry()
		local registry = TypeDecoder.newRegistry()
		registry:register(0x01, "String", function(reader, count)
			reader:need(count * 4, "string values")
			local values = table.create(count)
			for i = 1, count do
				values[i] = reader:string("string value")
			end
			return values
		end)
		registry:register(0x02, "bool", decodeBools)
		registry:register(0x03, "int", function(reader, count)
			return reader:interleavedI32(count, "int values")
		end)
		registry:register(0x04, "float", function(reader, count)
			return reader:interleavedF32(count, "float values")
		end)
		registry:register(0x05, "double", function(reader, count)
			reader:need(count * 8, "double values")
			local values = table.create(count)
			for i = 1, count do
				values[i] = reader:f64()
			end
			return values
		end)
		registry:register(0x06, "UDim", function(reader, count)
			local scale = reader:interleavedF32(count, "UDim scales")
			local offset = reader:interleavedI32(count, "UDim offsets")
			local values = table.create(count)
			for i = 1, count do
				values[i] = UDim.new(scale[i], offset[i])
			end
			return values
		end)
		registry:register(0x07, "UDim2", function(reader, count)
			local xs = reader:interleavedF32(count, "UDim2 X scales")
			local ys = reader:interleavedF32(count, "UDim2 Y scales")
			local xo = reader:interleavedI32(count, "UDim2 X offsets")
			local yo = reader:interleavedI32(count, "UDim2 Y offsets")
			local values = table.create(count)
			for i = 1, count do
				values[i] = UDim2.new(xs[i], xo[i], ys[i], yo[i])
			end
			return values
		end)
		registry:register(0x08, "Ray", function(reader, count)
			reader:need(count * 24, "Ray values")
			return collect(count, function()
				local ox, oy, oz = reader:f32(), reader:f32(), reader:f32()
				local dx, dy, dz = reader:f32(), reader:f32(), reader:f32()
				return Ray.new(Vector3.new(ox, oy, oz), Vector3.new(dx, dy, dz))
			end)
		end)
		registry:register(0x09, "Faces", function(reader, count)
			reader:need(count, "Faces values")
			return collect(count, function()
				return Values.faces(bit32.band(reader:u8(), 0x3F))
			end)
		end)
		registry:register(0x0A, "Axes", function(reader, count)
			reader:need(count, "Axes values")
			return collect(count, function()
				return Values.axes(bit32.band(reader:u8(), 0x07))
			end)
		end)
		registry:register(0x0B, "BrickColor", function(reader, count)
			local numbers = reader:interleavedU32(count, "BrickColor values")
			return collect(count, function(i)
				return Values.brickColor(numbers[i])
			end)
		end)
		registry:register(0x0C, "Color3", function(reader, count)
			local r = reader:interleavedF32(count, "Color3 R")
			local g = reader:interleavedF32(count, "Color3 G")
			local b = reader:interleavedF32(count, "Color3 B")
			local values = table.create(count)
			for i = 1, count do
				values[i] = Color3.new(r[i], g[i], b[i])
			end
			return values
		end)
		registry:register(0x0D, "Vector2", function(reader, count)
			local x = reader:interleavedF32(count, "Vector2 X")
			local y = reader:interleavedF32(count, "Vector2 Y")
			local values = table.create(count)
			for i = 1, count do
				values[i] = Vector2.new(x[i], y[i])
			end
			return values
		end)
		registry:register(0x0E, "Vector3", function(reader, count)
			local x = reader:interleavedF32(count, "Vector3 X")
			local y = reader:interleavedF32(count, "Vector3 Y")
			local z = reader:interleavedF32(count, "Vector3 Z")
			local values = table.create(count)
			for i = 1, count do
				values[i] = Vector3.new(x[i], y[i], z[i])
			end
			return values
		end)
		registry:register(0x10, "CFrame", decodeCFrames)
		registry:register(0x12, "token", function(reader, count)
			local numbers = reader:interleavedU32(count, "Enum values")
			local values = table.create(count)
			for i = 1, count do
				values[i] = Values.token(numbers[i])
			end
			return values
		end)
		registry:register(0x13, "Ref", function(reader, count)
			local referents = reader:referents(count, "Referent values")
			local values = table.create(count)
			for i = 1, count do
				values[i] = Values.reference(TypeDecoder.referentName(referents[i]))
			end
			return values
		end)
		registry:register(0x14, "Vector3int16", function(reader, count)
			reader:need(count * 6, "Vector3int16 values")
			return collect(count, function()
				return Values.vector3int16(reader:i16(), reader:i16(), reader:i16())
			end)
		end)
		registry:register(0x15, "NumberSequence", function(reader, count)
			local values = table.create(count)
			local errors = nil
			for i = 1, count do
				local keypoints = reader:u32("NumberSequence keypoint count")
				reader:need(keypoints * 12, "NumberSequence keypoints")
				local rows = table.create(keypoints)
				for k = 1, keypoints do
					rows[k] = { reader:f32(), reader:f32(), reader:f32() }
				end
				local value, message = Values.numberSequence(rows)
				if value == nil then
					errors = setError(errors, i, message)
				else
					values[i] = value
				end
			end
			return values, errors
		end)
		registry:register(0x16, "ColorSequence", function(reader, count)
			local values = table.create(count)
			local errors = nil
			for i = 1, count do
				local keypoints = reader:u32("ColorSequence keypoint count")
				reader:need(keypoints * 20, "ColorSequence keypoints")
				local rows = table.create(keypoints)
				for k = 1, keypoints do
					local time, r, g, b = reader:f32(), reader:f32(), reader:f32(), reader:f32()
					reader:f32() -- envelope: serialized but unused
					rows[k] = { time, r, g, b }
				end
				local value, message = Values.colorSequence(rows)
				if value == nil then
					errors = setError(errors, i, message)
				else
					values[i] = value
				end
			end
			return values, errors
		end)
		registry:register(0x17, "NumberRange", function(reader, count)
			reader:need(count * 8, "NumberRange values")
			return collect(count, function()
				return Values.numberRange(reader:f32(), reader:f32())
			end)
		end)
		registry:register(0x18, "Rect", function(reader, count)
			local minX = reader:interleavedF32(count, "Rect Min.X")
			local minY = reader:interleavedF32(count, "Rect Min.Y")
			local maxX = reader:interleavedF32(count, "Rect Max.X")
			local maxY = reader:interleavedF32(count, "Rect Max.Y")
			return collect(count, function(i)
				return Rect.new(minX[i], minY[i], maxX[i], maxY[i])
			end)
		end)
		registry:register(0x19, "PhysicalProperties", function(reader, count)
			local values = table.create(count)
			local errors = nil
			for i = 1, count do
				local flags = reader:u8("PhysicalProperties flags")
				if bit32.band(flags, 1) == 0 then
					values[i] = TypeRegistry.NoValue -- default physics: leave the property untouched
				else
					local acoustic = bit32.band(flags, 2) ~= 0
					reader:need(acoustic and 24 or 20, "custom physical properties")
					local density, friction, elasticity = reader:f32(), reader:f32(), reader:f32()
					local frictionWeight, elasticityWeight = reader:f32(), reader:f32()
					local absorption = acoustic and reader:f32() or nil
					local value, message = Values.physicalProperties(
						density,
						friction,
						elasticity,
						frictionWeight,
						elasticityWeight,
						absorption
					)
					if value == nil then
						errors = setError(errors, i, message)
					else
						values[i] = value
					end
				end
			end
			return values, errors
		end)
		registry:register(0x1A, "Color3uint8", function(reader, count)
			reader:need(count * 3, "Color3uint8 values")
			local r = reader:bytes(count)
			local g = reader:bytes(count)
			local b = reader:bytes(count)
			return collect(count, function(i)
				return Values.color3Bytes(string.byte(r, i), string.byte(g, i), string.byte(b, i))
			end)
		end)
		registry:register(0x1B, "int64", function(reader, count)
			return reader:interleavedI64(count, "int64 values")
		end)
		registry:register(0x1C, "SharedString", function(reader, count)
			local indices = reader:interleavedU32(count, "SharedString indices")
			local values = table.create(count)
			for i = 1, count do
				values[i] = Values.sharedString(tostring(indices[i]))
			end
			return values
		end)
		registry:registerUnsupported(
			0x1D,
			"Bytecode",
			"precompiled Luau bytecode is never interpreted or loaded (unsigned bytecode is unsafe)"
		)
		registry:register(0x1E, "OptionalCoordinateFrame", function(reader, count)
			local inner = reader:u8("OptionalCoordinateFrame inner type")
			if inner ~= 0x10 then
				Reader.raise(
					"InvalidValue",
					string.format(
						"OptionalCoordinateFrame must embed a CFrame column (0x10), found %s",
						TypeDecoder.hex(inner)
					)
				)
			end
			local frames, frameErrors = decodeCFrames(reader, count)
			local flagType = reader:u8("OptionalCoordinateFrame flag type")
			if flagType ~= 0x02 then
				Reader.raise(
					"InvalidValue",
					string.format(
						"OptionalCoordinateFrame must end with a bool column (0x02), found %s",
						TypeDecoder.hex(flagType)
					)
				)
			end
			local flags, flagErrors = decodeBools(reader, count)
			local values = table.create(count)
			local errors = nil
			for i = 1, count do
				if flagErrors and flagErrors[i] then
					errors = setError(errors, i, flagErrors[i])
				elseif flags[i] then
					if frames[i] ~= nil then
						values[i] = frames[i]
					else
						errors = setError(errors, i, frameErrors and frameErrors[i] or "malformed CFrame")
					end
				else
					values[i] = TypeRegistry.NoValue
				end
			end
			return values, errors
		end)
		registry:registerUnsupported(0x1F, "UniqueId", "engine-assigned identifiers are not assignable from scripts")
		registry:register(0x20, "Font", function(reader, count)
			local values = table.create(count)
			local errors = nil
			for i = 1, count do
				local family = reader:string("Font family")
				local weightNumber = reader:u16("Font weight")
				local styleNumber = reader:u8("Font style")
				reader:string("Font cached face ID") -- not exposed by any API
				local weight, werr = EnumParser.fromEnum(Enum.FontWeight, weightNumber)
				local style, serr = EnumParser.fromEnum(Enum.FontStyle, styleNumber)
				if not weight then
					errors = setError(errors, i, "Weight: " .. tostring(werr))
				elseif not style then
					errors = setError(errors, i, "Style: " .. tostring(serr))
				else
					local value, message = Values.font(family, weight, style)
					if value == nil then
						errors = setError(errors, i, message)
					else
						values[i] = value
					end
				end
			end
			return values, errors
		end)
		registry:register(0x21, "SecurityCapabilities", function(reader, count)
			return reader:interleavedI64(count, "SecurityCapabilities values")
		end)
		registry:register(0x22, "Content", function(reader, count)
			local kinds = reader:interleavedI32(count, "Content source types")
			local uriCount = reader:u32("Content URI count")
			reader:need(uriCount * 4, "Content URIs")
			local uris = table.create(uriCount)
			for i = 1, uriCount do
				uris[i] = reader:string("Content URI")
			end
			local objectCount = reader:u32("Content object count")
			reader:referents(objectCount, "Content object referents")
			local externalCount = reader:u32("Content external object count")
			reader:skip(externalCount * 4, "Content external object referents")
			local uriIndex = 0
			local values = table.create(count)
			local errors = nil
			for i = 1, count do
				local kind = kinds[i]
				if kind == 0 then
					values[i] = Values.content({ Kind = "None" })
				elseif kind == 1 then
					uriIndex += 1
					local uri = uris[uriIndex]
					if uri == nil then
						errors = setError(errors, i, "Content value refers to a URI that is not present in the chunk")
					elseif uri == "" then
						values[i] = Values.content({ Kind = "None" })
					else
						values[i] = Values.content({ Kind = "Uri", Uri = uri })
					end
				elseif kind == 2 then
					errors = setError(
						errors,
						i,
						"Content.fromObject references are not supported (object-backed content cannot be reconstructed)"
					)
				else
					errors = setError(errors, i, string.format("unknown Content source type %d", kind))
				end
			end
			return values, errors
		end)
		registry:registerUnsupported(
			0x23,
			"AssetContentMap",
			"voxel/bundle content maps are opaque and cannot be assigned from scripts"
		)
		return registry
	end
	return TypeDecoder
end

-- ======================================================================
-- vLoader module: Core/Context
-- ======================================================================
defs["Core/Context"] = function(script, require)
	local Diagnostics = require(script.Parent.Parent.Utilities.Diagnostics)
	local ReferenceResolver = require(script.Parent.ReferenceResolver)
	local PropertyParser = require(script.Parent.Parent.Serialization.PropertyParser)
	local Limits = require(script.Parent.Parent.Utilities.Limits)
	local Context = {}
	Context.__index = Context
	local DEFAULT_WAIT_INTERVAL = 10000
	local function normalise(options)
		options = options or {}
		if type(options) ~= "table" then
			error("[vLoader] options must be a table or nil", 3)
		end
		local function check(key: string, expected: string)
			local value = options[key]
			if value ~= nil and type(value) ~= expected then
				error(("[vLoader] option '%s' must be a %s, got %s"):format(key, expected, type(value)), 3)
			end
		end
		check("Debug", "boolean")
		check("Strict", "boolean")
		check("WaitInterval", "number")
		check("ScriptBuilder", "function")
		check("Services", "table")
		check("Registry", "table")
		check("BinaryRegistry", "table")
		return {
			Debug = options.Debug == true,
			Strict = options.Strict == true,
			WaitInterval = options.WaitInterval == nil and DEFAULT_WAIT_INTERVAL or options.WaitInterval,
			ScriptBuilder = options.ScriptBuilder,
			SourceMakerId = options.SourceMakerId or 123068958552495,
			Services = options.Services or {},
			Registry = options.Registry,
			BinaryRegistry = options.BinaryRegistry,
			Limits = Limits.resolve(options.Limits),
		}
	end
	function Context.new(options)
		local normalised = normalise(options)
		local diagnostics = Diagnostics.new(normalised)
		return setmetatable({
			Options = normalised,
			Diagnostics = diagnostics,
			Registry = normalised.Registry or PropertyParser.createRegistry(),
			References = ReferenceResolver.new(diagnostics),
			SharedStrings = {},
			Created = {}, -- instances created by this load (for rollback)
			InstanceCount = 0,
			_services = {},
			_sourceMaker = nil,
		}, Context)
	end
	function Context:getService(name: string)
		local injected = self.Options.Services[name]
		if injected ~= nil then
			return injected
		end
		if self._services[name] == nil then
			local ok, service = pcall(function()
				return game:GetService(name)
			end)
			self._services[name] = ok and service or false
		end
		return self._services[name] or nil
	end
	function Context:getSourceMaker()
		if self._sourceMaker == nil then
			local ok, maker = pcall(require, self.Options.SourceMakerId)
			self._sourceMaker = (ok and type(maker) == "function") and maker or false
			if not self._sourceMaker then
				self.Diagnostics:log("SourceMaker unavailable: " .. tostring(maker))
			end
		end
		return self._sourceMaker or nil
	end
	function Context:track(instance)
		table.insert(self.Created, instance)
	end
	return Context
end

-- ======================================================================
-- vLoader module: Core/Document
-- ======================================================================
defs["Core/Document"] = function(script, require)
	local XMLDocument = require(script.Parent.Parent.XML.Document)
	local Node = require(script.Parent.Parent.XML.Node)
	local BinaryDocument = require(script.Parent.Parent.Binary.Document)
	local ChunkReader = require(script.Parent.Parent.Binary.ChunkReader)
	local Limits = require(script.Parent.Parent.Utilities.Limits)
	local Document = {}
	function Document.detect(data: any): string?
		if type(data) ~= "string" then
			return nil
		end
		if ChunkReader.hasMagic(data) then
			return "binary"
		end
		return "xml"
	end
	function Document.read(data: any, options: any?)
		options = options or {}
		local format = options.Format or Document.detect(data)
		if format == "xml" then
			local model, err = XMLDocument.read(data)
			if not model then
				return nil, err, "Document"
			end
			return model, nil, nil
		elseif format == "binary" then
			if type(data) ~= "string" then
				return nil, "input must be a string containing RBXM binary data, got " .. type(data), "InvalidInput"
			end
			return BinaryDocument.read(data, options.Limits or Limits.resolve(nil), options.BinaryRegistry)
		end
		return nil,
			"input must be a string containing RBXMX XML or RBXM binary data, got " .. type(data),
			"InvalidInput"
	end
	function Document.walk(items, visit: (any, number) -> ())
		local stackItems, stackDepths = {}, {}
		local top = 0
		for i = #items, 1, -1 do
			top += 1
			stackItems[top], stackDepths[top] = items[i], 1
		end
		while top > 0 do
			local item, depth = stackItems[top], stackDepths[top]
			stackItems[top], stackDepths[top] = nil, nil
			top -= 1
			visit(item, depth)
			local children = item.Children
			for i = #children, 1, -1 do
				top += 1
				stackItems[top], stackDepths[top] = children[i], depth + 1
			end
		end
	end
	function Document.findProperty(item, name: string)
		for _, record in ipairs(item.Properties) do
			if record.Name == name then
				return record
			end
		end
		return nil
	end
	local function describeProperty(record)
		local out = { Name = record.Name, Type = record.Type }
		if record.Node ~= nil then
			out.Text = Node.rawText(record.Node)
			out.Node = record.Node
		else
			out.Value = record.Value
			out.TypeId = record.TypeId
			out.Error = record.Error
			out.Unsupported = record.Unsupported
			out.Empty = record.Empty
		end
		return out
	end
	local function describeItem(item)
		local properties = table.create(#item.Properties)
		for _, record in ipairs(item.Properties) do
			table.insert(properties, describeProperty(record))
		end
		return {
			Class = item.Class,
			Referent = item.Referent,
			Properties = properties,
			Children = {},
			IsService = item.IsService,
		}
	end
	function Document.describe(root)
		local described = describeItem(root)
		local stack = { { root, described } }
		while #stack > 0 do
			local top = table.remove(stack)
			local item, out = top[1], top[2]
			for _, child in ipairs(item.Children) do
				local childOut = describeItem(child)
				table.insert(out.Children, childOut)
				table.insert(stack, { child, childOut })
			end
		end
		return described
	end
	return Document
end

-- ======================================================================
-- vLoader module: Core/InstanceFactory
-- ======================================================================
defs["Core/InstanceFactory"] = function(script, require)
	local PropertyParser = require(script.Parent.Parent.Serialization.PropertyParser)
	local EnumParser = require(script.Parent.Parent.Serialization.EnumParser)
	local ContentParser = require(script.Parent.Parent.Serialization.ContentParser)
	local TypeRegistry = require(script.Parent.Parent.Properties.TypeRegistry)
	local InstanceFactory = {}
	local SCRIPT_CLASSES = { Script = true, LocalScript = true, ModuleScript = true }
	local function findProperty(item, name: string)
		for _, record in ipairs(item.Properties) do
			if record.Name == name then
				return record
			end
		end
		return nil
	end
	local function readProperty(ctx, item, name: string, info)
		local record = findProperty(item, name)
		if not record then
			return nil
		end
		local scoped = table.clone(info)
		scoped.Property = name
		scoped.Type = record.Type
		return PropertyParser.decode(ctx.Registry, ctx, record, scoped)
	end
	local function createPlain(ctx, className: string, info)
		local ok, result = pcall(Instance.new, className)
		if ok then
			return result
		end
		ctx.Diagnostics:increment("ClassesSubstituted")
		ctx.Diagnostics:warn(
			info,
			"ClassSubstituted",
			("cannot create class '%s' (unsupported, deprecated or removed): %s. Substituting a Folder so children and references still resolve"):format(
				className,
				tostring(result)
			)
		)
		local folder = Instance.new("Folder")
		folder.Name = className
		return folder
	end
	local function createScript(ctx, item, className: string, info)
		local diagnostics = ctx.Diagnostics
		local consumed = {}
		local source: string? = nil
		local status, value = readProperty(ctx, item, "Source", info)
		if status == PropertyParser.Status.Ok and type(value) == "string" then
			source = value
			consumed.Source = true
		elseif status == nil then
			diagnostics:warn(info, "MissingSource", "script has no Source property; creating it empty")
		elseif status == PropertyParser.Status.Unsupported then
			diagnostics:unsupported(table.clone(info), value)
		else
			diagnostics:increment("PropertiesFailed")
			diagnostics:fail(table.clone(info), "InvalidValue", "Source is malformed: " .. tostring(value))
			consumed.Source = true
		end
		local runContext = nil
		if className == "Script" then
			local rcStatus, rcValue = readProperty(ctx, item, "RunContext", info)
			if rcStatus == PropertyParser.Status.Ok and TypeRegistry.markerOf(rcValue) == "Deferred" then
				local itemValue, err = EnumParser.fromEnum(Enum.RunContext, rcValue.Number)
				if itemValue then
					if itemValue ~= Enum.RunContext.Legacy then
						runContext = itemValue
					end
					consumed.RunContext = true
				else
					diagnostics:increment("PropertiesFailed")
					diagnostics:fail(table.clone(info), "InvalidValue", "RunContext: " .. tostring(err))
					consumed.RunContext = true
				end
			end
		end
		if source == nil then
			local bare = createPlain(ctx, className, info)
			if runContext then
				local ok, err = pcall(function()
					bare.RunContext = runContext
				end)
				if ok then
					diagnostics:increment("PropertiesAssigned")
				else
					diagnostics:increment("PropertiesFailed")
					diagnostics:fail(
						table.clone(info),
						"AssignmentFailed",
						"could not set RunContext: " .. tostring(err)
					)
				end
			end
			return bare, consumed
		end
		local instance = nil
		local builder = ctx.Options.ScriptBuilder
		local spec = { source = source, type = className, runcontext = runContext }
		if builder then
			local ok, result = pcall(builder, spec)
			if ok and typeof(result) == "Instance" then
				instance = result
			else
				diagnostics:fail(
					table.clone(info),
					"ScriptBuilder",
					"custom ScriptBuilder failed: " .. tostring(result)
				)
			end
		else
			local maker = ctx:getSourceMaker()
			if maker then
				local ok, result = pcall(maker, spec)
				if ok and typeof(result) == "Instance" then
					instance = result
				else
					diagnostics:warn(
						info,
						"SourceMaker",
						"SourceMaker failed, trying direct Source assignment: " .. tostring(result)
					)
				end
			end
		end
		if instance == nil then
			instance = createPlain(ctx, className, info)
			local ok, err = pcall(function()
				instance.Source = source
				if runContext then
					instance.RunContext = runContext
				end
			end)
			if not ok then
				diagnostics:increment("PropertiesFailed")
				diagnostics:fail(
					table.clone(info),
					"ScriptSource",
					"could not set script Source (no SourceMaker available and direct assignment failed): "
						.. tostring(err)
				)
			end
		end
		diagnostics:increment("PropertiesAssigned")
		return instance, consumed
	end
	local function readFidelity(ctx, item, name: string, enumType, info)
		local status, value = readProperty(ctx, item, name, info)
		if status == PropertyParser.Status.Ok and TypeRegistry.markerOf(value) == "Deferred" then
			local enumItem, err = EnumParser.fromEnum(enumType, value.Number)
			if enumItem then
				return enumItem
			end
			ctx.Diagnostics:fail(table.clone(info), "InvalidValue", name .. ": " .. tostring(err))
		end
		return nil
	end
	local function meshUri(ctx, item, info)
		for _, name in ipairs({ "MeshContent", "MeshId" }) do
			local status, value = readProperty(ctx, item, name, info)
			if status == PropertyParser.Status.Ok then
				local descriptor = nil
				if TypeRegistry.markerOf(value) == "Content" then
					descriptor = value.Descriptor
				elseif type(value) == "string" then
					descriptor = { Kind = "Uri", Uri = value }
				end
				if descriptor and descriptor.Kind == "Uri" and descriptor.Uri ~= "" and descriptor.Uri ~= "null" then
					return descriptor
				end
			end
		end
		return nil
	end
	local function createMeshPart(ctx, item, info)
		local diagnostics = ctx.Diagnostics
		local descriptor = meshUri(ctx, item, info)
		if not descriptor then
			diagnostics:warn(
				info,
				"MissingMesh",
				"MeshPart has no valid MeshId/MeshContent; creating an empty MeshPart"
			)
			return Instance.new("MeshPart"), {}
		end
		local collision = readFidelity(ctx, item, "CollisionFidelity", Enum.CollisionFidelity, info)
			or Enum.CollisionFidelity.Default
		local render = readFidelity(ctx, item, "RenderFidelity", Enum.RenderFidelity, info)
			or Enum.RenderFidelity.Automatic
		local insertService = ctx:getService("InsertService")
		local lastError = "InsertService is unavailable"
		if insertService then
			local attempts = {}
			local content = ContentParser.toContent(descriptor)
			if content ~= nil then
				table.insert(attempts, content)
			end
			table.insert(attempts, descriptor.Uri)
			for _, meshId in ipairs(attempts) do
				local ok, result = pcall(function()
					return insertService:CreateMeshPartAsync(meshId, collision, render)
				end)
				if ok and result then
					return result,
						{ MeshId = true, MeshContent = true, CollisionFidelity = true, RenderFidelity = true }
				end
				lastError = tostring(result)
			end
		end
		diagnostics:fail(
			table.clone(info),
			"MeshCreation",
			("CreateMeshPartAsync failed for '%s': %s. Created an empty MeshPart instead"):format(
				descriptor.Uri,
				lastError
			)
		)
		return Instance.new("MeshPart"), {}
	end
	function InstanceFactory.create(ctx, item)
		local className = item.Class
		local referent = item.Referent
		local info = { Class = className, Referent = referent }
		local instance, consumed
		local created = true
		if className == nil or className == "" then
			ctx.Diagnostics:fail(info, "MalformedItem", "item has no class name; substituting a Folder")
			instance, consumed = Instance.new("Folder"), {}
		elseif SCRIPT_CLASSES[className] then
			instance, consumed = createScript(ctx, item, className, info)
		elseif className == "Terrain" then
			local workspaceService = ctx:getService("Workspace")
			local terrain = workspaceService and workspaceService:FindFirstChildOfClass("Terrain")
			if terrain then
				instance, consumed, created = terrain, {}, false
			else
				ctx.Diagnostics:warn(
					info,
					"MissingTerrain",
					"no Terrain instance available in Workspace; substituting a Folder"
				)
				instance, consumed = Instance.new("Folder"), {}
				instance.Name = "Terrain"
			end
		elseif className == "MeshPart" then
			instance, consumed = createMeshPart(ctx, item, info)
		else
			instance, consumed = createPlain(ctx, className, info), {}
		end
		if created then
			ctx:track(instance)
			ctx.Diagnostics:increment("InstancesCreated")
		end
		ctx.Diagnostics:log("created " .. tostring(className) .. " (referent " .. tostring(referent) .. ")")
		return instance, consumed
	end
	return InstanceFactory
end

-- ======================================================================
-- vLoader module: Core/Loader
-- ======================================================================
defs["Core/Loader"] = function(script, require)
	local Context = require(script.Parent.Context)
	local Document = require(script.Parent.Document)
	local InstanceFactory = require(script.Parent.InstanceFactory)
	local PropertyAssigner = require(script.Parent.PropertyAssigner)
	local PropertyMap = require(script.Parent.Parent.Properties.PropertyMap)
	local PropertyParser = require(script.Parent.Parent.Serialization.PropertyParser)
	local Loader = {}
	local function maybeYield(ctx)
		local interval = ctx.Options.WaitInterval
		if interval and interval > 0 and ctx.InstanceCount % interval == 0 then
			if task and task.wait then
				task.wait()
			end
		end
	end
	local function nameOf(item): string?
		for _, record in ipairs(item.Properties) do
			if record.Name == "Name" then
				local name = PropertyParser.stringValue(record)
				if name ~= nil then
					return name
				end
			end
		end
		return nil
	end
	local function constructItem(ctx, item)
		local instance, consumed = InstanceFactory.create(ctx, item)
		ctx.References:register(item.Referent, instance)
		local info = { Class = item.Class, Referent = item.Referent, Instance = nameOf(item) }
		for _, record in ipairs(item.Properties) do
			PropertyAssigner.assign(ctx, instance, record, info, consumed)
		end
		item.Properties = nil
		return instance
	end
	local function buildTree(ctx, rootItem)
		local rootInstance = constructItem(ctx, rootItem)
		local stack = { { Item = rootItem, Instance = rootInstance, Next = 1 } }
		while #stack > 0 do
			local frame = stack[#stack]
			local childItem = frame.Item.Children[frame.Next]
			if childItem ~= nil then
				frame.Next += 1
				table.insert(stack, { Item = childItem, Instance = constructItem(ctx, childItem), Next = 1 })
			else
				table.remove(stack)
				ctx.InstanceCount += 1
				maybeYield(ctx)
				local parentFrame = stack[#stack]
				if parentFrame then
					local ok, err = pcall(function()
						frame.Instance.Parent = parentFrame.Instance
					end)
					if not ok then
						ctx.Diagnostics:increment("PropertiesFailed")
						ctx.Diagnostics:fail(
							{ Class = frame.Item.Class, Referent = frame.Item.Referent, Property = "Parent" },
							"ParentAssignment",
							"could not parent to " .. tostring(parentFrame.Item.Class) .. ": " .. tostring(err)
						)
					end
				end
			end
		end
		return rootInstance
	end
	local function recordDocumentIssues(ctx, model)
		for _, issue in ipairs(model.Issues) do
			local category = issue.Category or "Document"
			if issue.Severity == "Error" then
				ctx.Diagnostics:fail(nil, category, issue.Message)
			else
				ctx.Diagnostics:warn(nil, category, issue.Message)
			end
		end
		for _, message in ipairs(model.SharedStrings.Errors) do
			ctx.Diagnostics:fail(nil, "SharedStrings", message)
		end
		local loaded = 0
		for _ in pairs(model.SharedStrings.Values) do
			loaded += 1
		end
		ctx.Diagnostics:increment("SharedStringsLoaded", loaded)
		ctx.SharedStrings = model.SharedStrings.Values
	end
	local function readModel(data, ctx, format: string?)
		return Document.read(data, {
			Format = format,
			Limits = ctx.Options.Limits,
			BinaryRegistry = ctx.Options.BinaryRegistry,
		})
	end
	function Loader.load(data: string, options, format: string?)
		local ctx = Context.new(options)
		local model, err = readModel(data, ctx, format)
		if not model then
			error("[vLoader] " .. tostring(err), 0)
		end
		local roots = {}
		local ok, failure = pcall(function()
			recordDocumentIssues(ctx, model)
			for _, item in ipairs(model.Items) do
				table.insert(roots, buildTree(ctx, item))
			end
			ctx.References:resolveAll()
		end)
		if not ok then
			for _, created in ipairs(ctx.Created) do
				pcall(function()
					created:Destroy()
				end)
			end
			error(failure, 0)
		end
		local report = ctx.Diagnostics:toReport()
		report.Version = model.Version
		report.Format = model.Format
		return roots, report
	end
	function Loader.parse(data: string, options, format: string?)
		local ctx = Context.new(options)
		local model, err = readModel(data, ctx, format)
		if not model then
			error("[vLoader] " .. tostring(err), 0)
		end
		local items
		if model.Format == "binary" then
			items = model.Items
		else
			items = {}
			for _, item in ipairs(model.Items) do
				table.insert(items, Document.describe(item))
			end
		end
		return {
			Format = model.Format,
			Version = model.Version,
			Document = model.Document,
			Root = model.Root,
			Items = items,
			SharedStrings = model.SharedStrings.Values,
			Issues = model.Issues,
			Header = model.Header,
			Metadata = model.Metadata,
			Chunks = model.Chunks,
		}
	end
	function Loader.validate(data: string, options, format: string?)
		local result = { Valid = true, Errors = {}, Warnings = {}, UnsupportedTypes = {} }
		local function addError(message, info)
			local entry = info and table.clone(info) or {}
			entry.Message = message
			table.insert(result.Errors, entry)
		end
		local okCtx, ctx = pcall(Context.new, options)
		if not okCtx then
			addError(tostring(ctx))
			result.Valid = false
			return result
		end
		local model, err, category = readModel(data, ctx, format)
		if not model then
			addError(tostring(err), { Category = category })
			result.Valid = false
			return result
		end
		result.Format = model.Format
		for _, issue in ipairs(model.Issues) do
			if issue.Severity == "Error" then
				addError(issue.Message, { Category = issue.Category })
			else
				table.insert(result.Warnings, { Message = issue.Message, Category = issue.Category })
			end
		end
		for _, message in ipairs(model.SharedStrings.Errors) do
			addError(message)
		end
		ctx.SharedStrings = model.SharedStrings.Values
		local referents = {}
		local refs = {}
		local info = {} -- one scratch table; entries that keep it take their own copy
		Document.walk(model.Items, function(item)
			local referent = item.Referent
			if referent then
				if referents[referent] then
					table.insert(
						result.Warnings,
						{ Message = "duplicate referent '" .. referent .. "'", Referent = referent }
					)
				end
				referents[referent] = true
			end
			local class = item.Class
			info.Class, info.Referent, info.Property, info.Type = class, referent, nil, nil
			if class == nil or class == "" then
				addError(
					"item has no class name" .. (item.Line and (" (line " .. tostring(item.Line) .. ")") or ""),
					info
				)
				return
			end
			for _, record in ipairs(item.Properties) do
				info.Property, info.Type = record.Name, record.Type
				if not info.Property then
					addError(
						"property has no name" .. (record.Line and (" (line " .. tostring(record.Line) .. ")") or ""),
						info
					)
					continue
				end
				if PropertyMap.resolve(info.Property) == "Skip" then
					continue
				end
				local status, value = PropertyParser.decode(ctx.Registry, ctx, record, info)
				if status == PropertyParser.Status.Unsupported then
					local entry = table.clone(info)
					entry.Message = value
					table.insert(result.UnsupportedTypes, entry)
				elseif status == PropertyParser.Status.Invalid then
					addError(value, info)
				elseif
					status == PropertyParser.Status.Ok
					and type(value) == "table"
					and rawget(value, "__vLoaderMarker") == "Reference"
				then
					table.insert(refs, { Referent = value.Referent, Info = table.clone(info) })
				end
			end
		end)
		for _, ref in ipairs(refs) do
			if ref.Referent ~= "null" and not referents[ref.Referent] then
				addError("reference to unknown referent '" .. ref.Referent .. "'", ref.Info)
			end
		end
		result.Valid = #result.Errors == 0 and not (ctx.Options.Strict and #result.UnsupportedTypes > 0)
		return result
	end
	return Loader
end

-- ======================================================================
-- vLoader module: Core/PropertyAssigner
-- ======================================================================
defs["Core/PropertyAssigner"] = function(script, require)
	local PropertyMap = require(script.Parent.Parent.Properties.PropertyMap)
	local PropertyParser = require(script.Parent.Parent.Serialization.PropertyParser)
	local ContentParser = require(script.Parent.Parent.Serialization.ContentParser)
	local EnumParser = require(script.Parent.Parent.Serialization.EnumParser)
	local PropertyAssigner = {}
	function PropertyAssigner.classify(message: string): string
		local lower = string.lower(tostring(message))
		if string.find(lower, "is not a valid member", 1, true) then
			return "UnknownProperty"
		elseif
			string.find(lower, "read only", 1, true)
			or string.find(lower, "read-only", 1, true)
			or string.find(lower, "lacking capability", 1, true)
			or string.find(lower, "cannot be assigned", 1, true)
			or string.find(lower, "cannot write", 1, true)
		then
			return "ReadOnly"
		elseif
			string.find(lower, "expected", 1, true)
			or string.find(lower, "invalid argument", 1, true)
			or string.find(lower, "out of range", 1, true)
		then
			return "InvalidValue"
		end
		return "AssignmentFailed"
	end
	local function readProperty(instance, property)
		return instance[property]
	end
	local function writeProperty(instance, property, value)
		instance[property] = value
	end
	local liveTypes = {}
	local function liveType(instance, property)
		local className = instance.ClassName
		local byProperty = liveTypes[className]
		if byProperty == nil then
			byProperty = {}
			liveTypes[className] = byProperty
		end
		local entry = byProperty[property]
		if entry == nil then
			local ok, current = pcall(readProperty, instance, property)
			if ok then
				local kind = typeof(current)
				entry = { Kind = kind, EnumType = kind == "EnumItem" and current.EnumType or nil }
			else
				entry = false
			end
			byProperty[property] = entry
		end
		if entry then
			return entry.Kind, entry.EnumType
		end
		return nil, nil
	end
	local function adaptContent(instance, property: string, descriptor)
		local kind = liveType(instance, property)
		if kind == "Content" then
			local content = ContentParser.toContent(descriptor)
			if content == nil then
				return nil, "Content datatype is not available in this environment"
			end
			return content
		elseif kind == "string" then
			return ContentParser.toString(descriptor)
		end
		if string.sub(property, -7) == "Content" then
			local content = ContentParser.toContent(descriptor)
			if content ~= nil then
				return content
			end
		end
		return ContentParser.toString(descriptor)
	end
	local function adaptNumber(instance, property: string, value: number)
		local kind, current = liveType(instance, property) -- (current = the EnumType for enum properties)
		if kind == "BrickColor" then
			local ok, color = pcall(BrickColor.new, value)
			if ok then
				return color
			end
			return nil, "invalid BrickColor number " .. tostring(value)
		elseif kind == "EnumItem" then
			return EnumParser.fromEnum(current, value)
		end
		return value
	end
	local function applyTags(instance, packed: string)
		for tag in string.gmatch(packed, "[^%z]+") do
			instance:AddTag(tag)
		end
	end
	local function record(ctx, info, category: string, message: string)
		local diagnostics = ctx.Diagnostics
		diagnostics:increment("PropertiesFailed")
		if category == "UnknownProperty" or category == "ReadOnly" then
			if ctx.Options.Strict then
				diagnostics:fail(info, category, message)
			else
				diagnostics:warn(info, category, message)
			end
		else
			diagnostics:fail(info, category, message)
		end
	end
	local function isPackedTags(serializedName: string, ptype: string?): boolean
		return serializedName == "Tags" and (ptype == "BinaryString" or ptype == "String")
	end
	function PropertyAssigner.assign(ctx, instance, prop, info, consumed)
		local diagnostics = ctx.Diagnostics
		local serializedName = prop.Name
		local ptype = prop.Type
		info.Property = serializedName
		info.Type = ptype
		if not serializedName then
			diagnostics:increment("PropertiesFailed")
			diagnostics:fail(info, "MalformedProperty", "<" .. tostring(ptype) .. "> property has no name")
			return
		end
		if consumed and consumed[serializedName] then
			return
		end
		local action, target, unsupported = PropertyMap.resolve(serializedName)
		if action == "Skip" then
			if unsupported and PropertyParser.isEmpty(prop) then
				return -- empty blob: nothing is lost
			end
			diagnostics:skip(info, unsupported and "UnsupportedFormat" or "Skipped", target)
			return
		end
		local realName = target
		local status, value = PropertyParser.decode(ctx.Registry, ctx, prop, info)
		if status == PropertyParser.Status.Unsupported then
			diagnostics:unsupported(info, value)
			return
		elseif status == PropertyParser.Status.Invalid then
			record(ctx, info, "InvalidValue", value)
			return
		elseif status == PropertyParser.Status.NoValue then
			if diagnostics.Debug then
				diagnostics:log("no value to assign for " .. serializedName)
			end
			return
		end
		local marker = type(value) == "table" and rawget(value, "__vLoaderMarker") or nil
		if marker == "Reference" then
			ctx.References:defer(instance, realName, value.Referent, table.clone(info))
			return
		elseif marker == "Deferred" then
			local resolved, err = value.Resolve(instance, realName)
			if resolved == nil then
				record(ctx, info, "InvalidValue", err or "could not resolve value")
				return
			end
			value = resolved
		elseif marker == "Content" then
			local adapted, err = adaptContent(instance, realName, value.Descriptor)
			if adapted == nil then
				record(ctx, info, "InvalidValue", err or "could not convert content")
				return
			end
			value = adapted
		elseif
			type(value) == "number" and (ptype == "int" or ptype == "int64" or ptype == "float" or ptype == "double")
		then
			local adapted, err = adaptNumber(instance, realName, value)
			if adapted == nil then
				record(ctx, info, "InvalidValue", err or "could not convert number")
				return
			end
			value = adapted
		end
		if isPackedTags(serializedName, ptype) and type(value) == "string" then
			local ok, err = pcall(applyTags, instance, value)
			if ok then
				diagnostics:increment("PropertiesAssigned")
			else
				record(ctx, info, "AssignmentFailed", tostring(err))
			end
			return
		end
		local ok, err = pcall(writeProperty, instance, realName, value)
		if ok then
			diagnostics:increment("PropertiesAssigned")
		else
			record(ctx, info, PropertyAssigner.classify(err), tostring(err))
		end
	end
	return PropertyAssigner
end

-- ======================================================================
-- vLoader module: Core/ReferenceResolver
-- ======================================================================
defs["Core/ReferenceResolver"] = function(script, require)
	local ReferenceResolver = {}
	ReferenceResolver.__index = ReferenceResolver
	local function assignReference(instance, property, target)
		instance[property] = target -- nil clears the reference
	end
	function ReferenceResolver.new(diagnostics)
		return setmetatable({
			_diagnostics = diagnostics,
			_referents = {},
			_pending = {},
		}, ReferenceResolver)
	end
	function ReferenceResolver:register(referent: string?, instance)
		if referent == nil then
			return
		end
		if self._referents[referent] ~= nil then
			self._diagnostics:warn(
				{ Referent = referent, Class = instance.ClassName },
				"DuplicateReferent",
				"referent '" .. referent .. "' is used by more than one Item; later references resolve to the last one"
			)
		end
		self._referents[referent] = instance
	end
	function ReferenceResolver:isRegistered(referent: string): boolean
		return self._referents[referent] ~= nil
	end
	function ReferenceResolver:defer(instance, property: string, referent: string, info)
		table.insert(self._pending, { Instance = instance, Property = property, Referent = referent, Info = info })
	end
	function ReferenceResolver:pendingCount(): number
		return #self._pending
	end
	function ReferenceResolver:resolveAll()
		local diagnostics = self._diagnostics
		for _, entry in ipairs(self._pending) do
			local info = entry.Info
			local target
			local ok = true
			if entry.Referent ~= "null" then
				target = self._referents[entry.Referent]
				if target == nil then
					ok = false
					diagnostics:increment("ReferencesFailed")
					diagnostics:fail(
						info,
						"UnresolvedReference",
						"no Item with referent '" .. entry.Referent .. "' exists in this file"
					)
				end
			end
			if ok then
				local success, err = pcall(assignReference, entry.Instance, entry.Property, target)
				if success then
					diagnostics:increment("ReferencesResolved")
				else
					diagnostics:increment("ReferencesFailed")
					diagnostics:fail(
						info,
						"ReferenceAssignment",
						"could not assign reference '" .. entry.Referent .. "': " .. tostring(err)
					)
				end
			end
		end
		self._pending = {}
	end
	return ReferenceResolver
end

-- ======================================================================
-- vLoader module: Properties/PropertyMap
-- ======================================================================
defs["Properties/PropertyMap"] = function(script, require)
	local PropertyMap = {}
	PropertyMap.Map = {
		["size"] = "Size",
		["shape"] = "Shape",
		["formFactorRaw"] = "FormFactor",
		["Color3uint8"] = "Color",
		["MaterialVariantSerialized"] = "MaterialVariant",
		["Part0Internal"] = "Part0",
		["Part1Internal"] = "Part1",
		["AttributesSerialize"] = false,
		["PhysicsData"] = false,
		["MeshData"] = false,
		["MeshData2"] = false,
		["ChildData"] = false,
		["ChildData2"] = false,
		["Capabilities"] = false,
		["DefinesCapabilities"] = false,
		["SourceAssetId"] = false,
		["UniqueId"] = false,
		["ScriptGuid"] = false,
		["LocalizationMatchIdentifier"] = false,
		["LocalizationMatchedSourceText"] = false,
		["TexturePack"] = false,
		["TexturePackMetadata"] = false,
		["Source"] = false,
		["RunContext"] = false,
	}
	PropertyMap.SkipReasons = {
		AttributesSerialize = "Attributes use an undocumented packed binary format",
		PhysicsData = "CSG PhysicsData is an undocumented binary format; unions will look like their bounding box",
		MeshData = "CSG mesh data is an undocumented binary format",
		MeshData2 = "CSG mesh data is an undocumented binary format",
		ChildData = "CSG child data is an undocumented binary format",
		ChildData2 = "CSG child data is an undocumented binary format",
		Capabilities = "SecurityCapabilities cannot be written without Roblox security permission",
		DefinesCapabilities = "SecurityCapabilities cannot be written without Roblox security permission",
		SourceAssetId = "read-only; engine assigns it",
		UniqueId = "read-only; engine assigns it",
		ScriptGuid = "internal; not scriptable",
		LocalizationMatchIdentifier = "internal localization bookkeeping; not scriptable",
		LocalizationMatchedSourceText = "internal localization bookkeeping; not scriptable",
		TexturePack = "legacy property; not settable",
		TexturePackMetadata = "legacy property; not settable",
		Source = "only valid on script classes, where InstanceFactory applies it",
		RunContext = "only valid on Script, where InstanceFactory applies it",
	}
	PropertyMap.Unsupported = {
		AttributesSerialize = true,
		PhysicsData = true,
		MeshData = true,
		MeshData2 = true,
		ChildData = true,
		ChildData2 = true,
	}
	local MEMO_LIMIT = 4096
	local memo = {}
	local memoSize = 0
	function PropertyMap.resolve(serializedName: string)
		local hit = memo[serializedName]
		if hit then
			return hit[1], hit[2], hit[3]
		end
		local action, target, unsupported
		local mapped = PropertyMap.Map[serializedName]
		if mapped == false then
			action, target, unsupported =
				"Skip",
				PropertyMap.SkipReasons[serializedName] or "explicitly skipped",
				PropertyMap.Unsupported[serializedName] == true
		elseif type(mapped) == "string" then
			action, target = "Rename", mapped
		else
			action, target = "Default", (string.gsub(serializedName, "^%l", string.upper))
		end
		if memoSize < MEMO_LIMIT then
			memoSize += 1
			memo[serializedName] = { action, target, unsupported }
		end
		return action, target, unsupported
	end
	function PropertyMap.register(serializedName: string, target, reason: string?, unsupported: boolean?)
		table.clear(memo)
		memoSize = 0
		PropertyMap.Map[serializedName] = target
		if target == false then
			PropertyMap.SkipReasons[serializedName] = reason or "explicitly skipped"
			PropertyMap.Unsupported[serializedName] = unsupported or nil
		end
	end
	return PropertyMap
end

-- ======================================================================
-- vLoader module: Properties/TypeHandlers/CFrame
-- ======================================================================
defs["Properties/TypeHandlers/CFrame"] = function(script, require)
	local Node = require(script.Parent.Parent.Parent.XML.Node)
	local Fields = require(script.Parent.Parent.Parent.Utilities.Fields)
	local TypeRegistry = require(script.Parent.Parent.TypeRegistry)
	local Values = require(script.Parent.Parent.Parent.Serialization.Values)
	local CFrameHandlers = {}
	local function parseCFrame(node)
		local v, err = Fields.numbers(node, Values.CFrameComponents)
		if not v then
			return nil, err
		end
		return Values.cframe(v)
	end
	function CFrameHandlers.register(registry)
		registry:register("CoordinateFrame", parseCFrame)
		registry:register("CFrame", parseCFrame)
		registry:register("OptionalCoordinateFrame", function(node)
			local inner = Node.firstChild(node, "CFrame") or Node.firstChild(node, "CoordinateFrame")
			if not inner then
				return TypeRegistry.NoValue
			end
			return parseCFrame(inner)
		end)
	end
	return CFrameHandlers
end

-- ======================================================================
-- vLoader module: Properties/TypeHandlers/Color
-- ======================================================================
defs["Properties/TypeHandlers/Color"] = function(script, require)
	local Node = require(script.Parent.Parent.Parent.XML.Node)
	local Fields = require(script.Parent.Parent.Parent.Utilities.Fields)
	local Values = require(script.Parent.Parent.Parent.Serialization.Values)
	local Color = {}
	local function hasElementChildren(node)
		for _, child in ipairs(node.children) do
			if child.tag ~= nil then
				return true
			end
		end
		return false
	end
	function Color.register(registry)
		registry:register("Color3", function(node)
			if Node.firstChild(node, "R") then
				local v, err = Fields.numbers(node, { "R", "G", "B" })
				if not v then
					return nil, err
				end
				return Color3.new(v[1], v[2], v[3])
			end
			local uintNode = Node.firstChild(node, "uint")
			if uintNode then
				local packed, err = Fields.packedInteger(uintNode)
				if not packed then
					return nil, err
				end
				return Values.color3Packed(packed)
			end
			if not hasElementChildren(node) then
				local packed, err = Fields.packedInteger(node)
				if not packed then
					return nil, err
				end
				return Values.color3Packed(packed)
			end
			return nil, "expected <R>/<G>/<B>, <uint> or a packed integer"
		end)
		registry:register("Color3uint8", function(node)
			if Node.firstChild(node, "R") then
				local v, err = Fields.numbers(node, { "R", "G", "B" })
				if not v then
					return nil, err
				end
				for i, n in ipairs(v) do
					if n ~= math.floor(n) or n < 0 or n > 255 then
						return nil, "color byte out of range 0-255: " .. tostring(n)
					end
				end
				return Values.color3Bytes(v[1], v[2], v[3])
			end
			local packed, err = Fields.packedInteger(node)
			if not packed then
				return nil, err
			end
			return Values.color3Packed(packed)
		end)
	end
	return Color
end

-- ======================================================================
-- vLoader module: Properties/TypeHandlers/Geometry
-- ======================================================================
defs["Properties/TypeHandlers/Geometry"] = function(script, require)
	local Node = require(script.Parent.Parent.Parent.XML.Node)
	local Fields = require(script.Parent.Parent.Parent.Utilities.Fields)
	local TypeRegistry = require(script.Parent.Parent.TypeRegistry)
	local Values = require(script.Parent.Parent.Parent.Serialization.Values)
	local Geometry = {}
	function Geometry.register(registry)
		registry:register("PhysicalProperties", function(node)
			local custom = Node.childText(node, "CustomPhysics")
			if custom == "false" then
				return TypeRegistry.NoValue -- default physics: leave property untouched
			elseif custom ~= nil and custom ~= "true" then
				return nil, "<CustomPhysics> must be 'true' or 'false', got '" .. custom .. "'"
			end
			local v, err =
				Fields.numbers(node, { "Density", "Friction", "Elasticity", "FrictionWeight", "ElasticityWeight" })
			if not v then
				return nil, err
			end
			local acoustic = nil
			if Node.firstChild(node, "AcousticAbsorption") then
				local a, aerr = Fields.number(node, "AcousticAbsorption")
				if not a then
					return nil, aerr
				end
				acoustic = a
			end
			return Values.physicalProperties(v[1], v[2], v[3], v[4], v[5], acoustic)
		end)
	end
	return Geometry
end

-- ======================================================================
-- vLoader module: Properties/TypeHandlers/Miscellaneous
-- ======================================================================
defs["Properties/TypeHandlers/Miscellaneous"] = function(script, require)
	local Node = require(script.Parent.Parent.Parent.XML.Node)
	local Fields = require(script.Parent.Parent.Parent.Utilities.Fields)
	local EnumParser = require(script.Parent.Parent.Parent.Serialization.EnumParser)
	local Values = require(script.Parent.Parent.Parent.Serialization.Values)
	local Miscellaneous = {}
	local function enumFromText(enumType, text)
		local number = Fields.parseNumber(text)
		if number then
			return EnumParser.fromEnum(enumType, number)
		end
		return EnumParser.fromName(enumType, text)
	end
	function Miscellaneous.register(registry)
		registry:register("Font", function(node)
			local family = nil
			local familyNode = Node.firstChild(node, "Family")
			if familyNode then
				local url = Node.firstChild(familyNode, "url") or Node.firstChild(familyNode, "uri")
				local text = url and Node.trimmedText(url) or Node.trimmedText(familyNode)
				if text ~= "" then
					family = text
				end
			end
			local weight = nil
			local weightText = Node.childText(node, "Weight")
			if weightText then
				local item, err = enumFromText(Enum.FontWeight, weightText)
				if not item then
					return nil, "Weight: " .. err
				end
				weight = item
			end
			local style = nil
			local styleText = Node.childText(node, "Style")
			if styleText then
				local item, err = enumFromText(Enum.FontStyle, styleText)
				if not item then
					return nil, "Style: " .. err
				end
				style = item
			end
			return Values.font(family, weight, style)
		end)
	end
	return Miscellaneous
end

-- ======================================================================
-- vLoader module: Properties/TypeHandlers/Primitive
-- ======================================================================
defs["Properties/TypeHandlers/Primitive"] = function(script, require)
	local Node = require(script.Parent.Parent.Parent.XML.Node)
	local Fields = require(script.Parent.Parent.Parent.Utilities.Fields)
	local BinaryString = require(script.Parent.Parent.Parent.Serialization.BinaryString)
	local ContentParser = require(script.Parent.Parent.Parent.Serialization.ContentParser)
	local SharedStrings = require(script.Parent.Parent.Parent.Serialization.SharedStrings)
	local Values = require(script.Parent.Parent.Parent.Serialization.Values)
	local Primitive = {}
	local function integerNode(node)
		local value = Fields.parseNumber(Node.rawText(node))
		if value == nil then
			return nil, "expected a number, got '" .. Node.trimmedText(node) .. "'"
		end
		return value, nil
	end
	function Primitive.register(registry)
		local function exactText(node)
			return Node.rawText(node)
		end
		registry:register("string", exactText)
		registry:register("ProtectedString", exactText)
		registry:register("BinaryString", function(node)
			return BinaryString.decode(node)
		end)
		registry:register("SharedString", function(node, ctx)
			local key = Node.trimmedText(node)
			if key == "" then
				return nil, "SharedString has no identifier"
			end
			return SharedStrings.resolve(ctx, key)
		end)
		registry:register("bool", function(node)
			local text = Node.trimmedText(node)
			if text == "true" then
				return true
			elseif text == "false" then
				return false
			end
			return nil, "expected 'true' or 'false', got '" .. text .. "'"
		end)
		for _, name in ipairs({ "float", "double", "int", "int64" }) do
			registry:register(name, integerNode)
		end
		registry:register("token", function(node)
			local number = Fields.parseNumber(Node.rawText(node))
			if number == nil or number ~= math.floor(number) then
				return nil, "token must be an integer, got '" .. Node.trimmedText(node) .. "'"
			end
			return Values.token(number)
		end)
		registry:register("BrickColor", function(node)
			local number = Fields.parseNumber(Node.rawText(node))
			if number == nil or number ~= math.floor(number) then
				return nil, "BrickColor must be an integer palette number, got '" .. Node.trimmedText(node) .. "'"
			end
			return Values.brickColor(number)
		end)
		registry:register("Ref", function(node)
			local text = Node.trimmedText(node)
			if text == "" then
				text = "null"
			end
			return Values.reference(text)
		end)
		local function content(node)
			local descriptor, err = ContentParser.parse(node)
			if not descriptor then
				return nil, err
			end
			return Values.content(descriptor)
		end
		registry:register("Content", content)
		registry:register("ContentId", content)
		registry:register("SecurityCapabilities", function(node)
			return Fields.packedInteger(node)
		end)
	end
	return Primitive
end

-- ======================================================================
-- vLoader module: Properties/TypeHandlers/Sequence
-- ======================================================================
defs["Properties/TypeHandlers/Sequence"] = function(script, require)
	local Node = require(script.Parent.Parent.Parent.XML.Node)
	local Fields = require(script.Parent.Parent.Parent.Utilities.Fields)
	local Values = require(script.Parent.Parent.Parent.Serialization.Values)
	local Sequence = {}
	local function hasKeypointChildren(node)
		return Node.firstChild(node, "Keypoint") ~= nil
	end
	function Sequence.register(registry)
		registry:register("NumberSequence", function(node)
			local rows = {}
			if hasKeypointChildren(node) then
				for _, kp in ipairs(Node.childrenWithTag(node, "Keypoint")) do
					local v, err = Fields.numbers(kp, { "Time", "Value" })
					if not v then
						return nil, "keypoint: " .. err
					end
					local envelope = 0
					if Node.firstChild(kp, "Envelope") then
						local e, eerr = Fields.number(kp, "Envelope")
						if not e then
							return nil, "keypoint: " .. eerr
						end
						envelope = e
					end
					table.insert(rows, { v[1], v[2], envelope })
				end
			else
				local nums, err = Fields.numberList(node)
				if not nums then
					return nil, err
				end
				if #nums % 3 ~= 0 then
					return nil, "NumberSequence data must be groups of 3 numbers (time value envelope), got " .. #nums
				end
				for i = 1, #nums, 3 do
					table.insert(rows, { nums[i], nums[i + 1], nums[i + 2] })
				end
			end
			return Values.numberSequence(rows)
		end)
		registry:register("ColorSequence", function(node)
			local rows = {}
			if hasKeypointChildren(node) then
				for _, kp in ipairs(Node.childrenWithTag(node, "Keypoint")) do
					local v, err = Fields.numbers(kp, { "Time", "R", "G", "B" })
					if not v then
						return nil, "keypoint: " .. err
					end
					table.insert(rows, v)
				end
			else
				local nums, err = Fields.numberList(node)
				if not nums then
					return nil, err
				end
				if #nums % 5 ~= 0 then
					return nil, "ColorSequence data must be groups of 5 numbers (time r g b a), got " .. #nums
				end
				for i = 1, #nums, 5 do
					table.insert(rows, { nums[i], nums[i + 1], nums[i + 2], nums[i + 3] })
				end
			end
			return Values.colorSequence(rows)
		end)
		registry:register("NumberRange", function(node)
			local minNode, maxNode = Node.firstChild(node, "min"), Node.firstChild(node, "max")
			local minv, maxv
			if minNode and maxNode then
				minv = Fields.parseNumber(Node.rawText(minNode))
				maxv = Fields.parseNumber(Node.rawText(maxNode))
			else
				local nums, err = Fields.numberList(node)
				if not nums then
					return nil, err
				end
				if #nums < 2 then
					return nil, "NumberRange needs a minimum and a maximum"
				end
				minv, maxv = nums[1], nums[2]
			end
			if minv == nil or maxv == nil then
				return nil, "NumberRange bounds must be numbers"
			end
			return Values.numberRange(minv, maxv)
		end)
	end
	return Sequence
end

-- ======================================================================
-- vLoader module: Properties/TypeHandlers/Vector
-- ======================================================================
defs["Properties/TypeHandlers/Vector"] = function(script, require)
	local Node = require(script.Parent.Parent.Parent.XML.Node)
	local Fields = require(script.Parent.Parent.Parent.Utilities.Fields)
	local Values = require(script.Parent.Parent.Parent.Serialization.Values)
	local Vector = {}
	function Vector.register(registry)
		registry:register("Vector3", function(node)
			local v, err = Fields.numbers(node, { "X", "Y", "Z" })
			if not v then
				return nil, err
			end
			return Vector3.new(v[1], v[2], v[3])
		end)
		registry:register("Vector2", function(node)
			local v, err = Fields.numbers(node, { "X", "Y" })
			if not v then
				return nil, err
			end
			return Vector2.new(v[1], v[2])
		end)
		registry:register("Vector3int16", function(node)
			local v, err = Fields.numbers(node, { "X", "Y", "Z" })
			if not v then
				return nil, err
			end
			return Values.vector3int16(v[1], v[2], v[3])
		end)
		registry:register("Vector2int16", function(node)
			local v, err = Fields.numbers(node, { "X", "Y" })
			if not v then
				return nil, err
			end
			return Values.vector2int16(v[1], v[2])
		end)
		registry:register("UDim", function(node)
			local v, err = Fields.numbers(node, { "S", "O" })
			if not v then
				return nil, err
			end
			return UDim.new(v[1], v[2])
		end)
		registry:register("UDim2", function(node)
			local v, err = Fields.numbers(node, { "XS", "XO", "YS", "YO" })
			if not v then
				return nil, err
			end
			return UDim2.new(v[1], v[2], v[3], v[4])
		end)
		local function corner(parent, tag)
			local child = Node.firstChild(parent, tag)
			if not child then
				return nil, "missing <" .. tag .. "> element"
			end
			return Fields.numbers(child, { "X", "Y" })
		end
		local function rect(node)
			local min, err = corner(node, "min")
			if not min then
				return nil, err
			end
			local max, err2 = corner(node, "max")
			if not max then
				return nil, err2
			end
			return Rect.new(min[1], min[2], max[1], max[2])
		end
		registry:register("Rect2D", rect)
		registry:register("Rect", rect)
		registry:register("Ray", function(node)
			local function vec(tag)
				local child = Node.firstChild(node, tag)
				if not child then
					return nil, "missing <" .. tag .. "> element"
				end
				local v, err = Fields.numbers(child, { "X", "Y", "Z" })
				if not v then
					return nil, "<" .. tag .. ">: " .. err
				end
				return Vector3.new(v[1], v[2], v[3])
			end
			local origin, err = vec("origin")
			if not origin then
				return nil, err
			end
			local direction, err2 = vec("direction")
			if not direction then
				return nil, err2
			end
			return Ray.new(origin, direction)
		end)
		local function mask(node, tag, bits)
			local child = Node.firstChild(node, tag)
			if not child then
				return nil, "missing <" .. tag .. "> element"
			end
			local value = Fields.parseNumber(Node.rawText(child))
			if value == nil or value ~= math.floor(value) or value < 0 or value >= 2 ^ bits then
				return nil, "<" .. tag .. "> must be an integer between 0 and " .. (2 ^ bits - 1)
			end
			return value
		end
		registry:register("Faces", function(node)
			local m, err = mask(node, "faces", 6)
			if not m then
				return nil, err
			end
			return Values.faces(m)
		end)
		registry:register("Axes", function(node)
			local m, err = mask(node, "axes", 3)
			if not m then
				return nil, err
			end
			return Values.axes(m)
		end)
	end
	return Vector
end

-- ======================================================================
-- vLoader module: Properties/TypeRegistry
-- ======================================================================
defs["Properties/TypeRegistry"] = function(script, require)
	local TypeRegistry = {}
	TypeRegistry.__index = TypeRegistry
	TypeRegistry.NoValue = table.freeze({ __vLoaderMarker = "NoValue" })
	function TypeRegistry.deferred(resolve)
		return { __vLoaderMarker = "Deferred", Resolve = resolve }
	end
	function TypeRegistry.reference(referent: string)
		return { __vLoaderMarker = "Reference", Referent = referent }
	end
	function TypeRegistry.markerOf(value): string?
		if type(value) == "table" then
			return rawget(value, "__vLoaderMarker")
		end
		return nil
	end
	function TypeRegistry.new()
		return setmetatable({ _handlers = {} }, TypeRegistry)
	end
	function TypeRegistry:register(typeName: string, handler, overwrite: boolean?)
		assert(type(typeName) == "string" and typeName ~= "", "type name must be a non-empty string")
		assert(type(handler) == "function", "handler must be a function")
		if self._handlers[typeName] and not overwrite then
			error(
				("a handler for '%s' is already registered (pass overwrite = true to replace it)"):format(typeName),
				2
			)
		end
		self._handlers[typeName] = handler
	end
	function TypeRegistry:unregister(typeName: string)
		self._handlers[typeName] = nil
	end
	function TypeRegistry:get(typeName: string)
		return self._handlers[typeName]
	end
	function TypeRegistry:has(typeName: string): boolean
		return self._handlers[typeName] ~= nil
	end
	function TypeRegistry:list(): { string }
		local names = {}
		for name in pairs(self._handlers) do
			table.insert(names, name)
		end
		table.sort(names)
		return names
	end
	return TypeRegistry
end

-- ======================================================================
-- vLoader module: Serialization/Base64
-- ======================================================================
defs["Serialization/Base64"] = function(script, require)
	local Base64 = {}
	local ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	local LOOKUP: { [number]: number } = {}
	for i = 1, #ALPHABET do
		LOOKUP[string.byte(ALPHABET, i)] = i - 1
	end
	function Base64.decode(data: string): (string?, string?)
		local out: { string } = {}
		local buffer, bits = 0, 0
		local padding = 0
		local count = 0
		for i = 1, #data do
			local byte = string.byte(data, i)
			if byte == 32 or byte == 9 or byte == 10 or byte == 13 then
				continue
			end
			if byte == 61 then -- '='
				padding += 1
				continue
			end
			if padding > 0 then
				return nil, "data after Base64 padding"
			end
			local value = LOOKUP[byte]
			if value == nil then
				return nil, string.format("invalid Base64 character %q at offset %d", string.char(byte), i)
			end
			count += 1
			buffer = bit32.bor(bit32.lshift(bit32.band(buffer, 0xFFFF), 6), value)
			bits += 6
			if bits >= 8 then
				bits -= 8
				table.insert(out, string.char(bit32.band(bit32.rshift(buffer, bits), 0xFF)))
			end
		end
		if padding > 2 or count % 4 == 1 then
			return nil, "truncated Base64 data"
		end
		return table.concat(out), nil
	end
	function Base64.encode(data: string): string
		local out: { string } = {}
		for i = 1, #data, 3 do
			local a, b, c = string.byte(data, i, i + 2)
			local n = bit32.lshift(a, 16) + bit32.lshift(b or 0, 8) + (c or 0)
			local c1 = bit32.band(bit32.rshift(n, 18), 63)
			local c2 = bit32.band(bit32.rshift(n, 12), 63)
			local c3 = bit32.band(bit32.rshift(n, 6), 63)
			local c4 = bit32.band(n, 63)
			table.insert(out, string.sub(ALPHABET, c1 + 1, c1 + 1))
			table.insert(out, string.sub(ALPHABET, c2 + 1, c2 + 1))
			table.insert(out, b and string.sub(ALPHABET, c3 + 1, c3 + 1) or "=")
			table.insert(out, c and string.sub(ALPHABET, c4 + 1, c4 + 1) or "=")
		end
		return table.concat(out)
	end
	return Base64
end

-- ======================================================================
-- vLoader module: Serialization/BinaryString
-- ======================================================================
defs["Serialization/BinaryString"] = function(script, require)
	local Base64 = require(script.Parent.Base64)
	local Node = require(script.Parent.Parent.XML.Node)
	local BinaryString = {}
	function BinaryString.decode(node: Node.Node): (string?, string?)
		local decoded, err = Base64.decode(Node.rawText(node))
		if decoded == nil then
			return nil, "invalid Base64 payload: " .. (err or "unknown error")
		end
		return decoded, nil
	end
	return BinaryString
end

-- ======================================================================
-- vLoader module: Serialization/ContentParser
-- ======================================================================
defs["Serialization/ContentParser"] = function(script, require)
	local Node = require(script.Parent.Parent.XML.Node)
	local ContentParser = {}
	type Descriptor = { Kind: "None" | "Uri", Uri: string? }
	function ContentParser.parse(node: Node.Node): (Descriptor?, string?)
		local element: Node.Node? = nil
		for _, child in ipairs(node.children) do
			if child.tag ~= nil then
				element = child
				break
			end
		end
		if not element then
			local text = Node.trimmedText(node)
			if text == "" then
				return { Kind = "None" }, nil
			end
			return { Kind = "Uri", Uri = text }, nil
		end
		local tag = element.tag
		if tag == "null" then
			return { Kind = "None" }, nil
		elseif tag == "url" or tag == "uri" then
			local uri = Node.trimmedText(element)
			if uri == "" then
				return { Kind = "None" }, nil
			end
			return { Kind = "Uri", Uri = uri }, nil
		elseif tag == "Ref" or tag == "Object" then
			return nil,
				"Content.fromObject references are not supported (object-backed content cannot be reconstructed from XML)"
		end
		return nil, "unrecognised Content child element <" .. tostring(tag) .. ">"
	end
	function ContentParser.toString(descriptor: Descriptor): string
		return descriptor.Uri or ""
	end
	function ContentParser.toContent(descriptor: Descriptor)
		if Content == nil then
			return nil
		end
		if descriptor.Kind == "None" then
			return Content.none
		end
		return Content.fromUri(descriptor.Uri)
	end
	return ContentParser
end

-- ======================================================================
-- vLoader module: Serialization/EnumParser
-- ======================================================================
defs["Serialization/EnumParser"] = function(script, require)
	local EnumParser = {}
	local itemsByValue = setmetatable({}, { __mode = "k" })
	local function indexOf(enumType)
		local index = itemsByValue[enumType]
		if index == nil then
			index = {}
			for _, item in ipairs(enumType:GetEnumItems()) do
				if index[item.Value] == nil then
					index[item.Value] = item -- first item wins, like the linear scan
				end
			end
			itemsByValue[enumType] = index
		end
		return index
	end
	function EnumParser.fromEnum(enumType, value: number): (any?, string?)
		local item = indexOf(enumType)[value]
		if item ~= nil then
			return item, nil
		end
		return nil, string.format("%d is not a valid value of Enum.%s", value, tostring(enumType))
	end
	function EnumParser.fromName(enumType, name: string): (any?, string?)
		for _, item in ipairs(enumType:GetEnumItems()) do
			if item.Name == name then
				return item, nil
			end
		end
		return nil, string.format("'%s' is not a member of Enum.%s", name, tostring(enumType))
	end
	local function readProperty(instance, propertyName)
		return instance[propertyName]
	end
	local enumTypes = {} -- class name -> property name -> EnumType
	function EnumParser.fromInstanceProperty(instance, propertyName: string, value: number): (any?, string?)
		local className = instance.ClassName
		local byProperty = enumTypes[className]
		if byProperty == nil then
			byProperty = {}
			enumTypes[className] = byProperty
		end
		local enumType = byProperty[propertyName]
		if enumType == nil then
			local readOk, current = pcall(readProperty, instance, propertyName)
			if not readOk then
				return nil, "cannot determine enum type: " .. tostring(current)
			end
			if typeof(current) ~= "EnumItem" then
				return nil, string.format("property is %s, not an enum", typeof(current))
			end
			enumType = current.EnumType
			byProperty[propertyName] = enumType
		end
		return EnumParser.fromEnum(enumType, value)
	end
	return EnumParser
end

-- ======================================================================
-- vLoader module: Serialization/PropertyParser
-- ======================================================================
defs["Serialization/PropertyParser"] = function(script, require)
	local TypeRegistry = require(script.Parent.Parent.Properties.TypeRegistry)
	local Node = require(script.Parent.Parent.XML.Node)
	local SharedStrings = require(script.Parent.SharedStrings)
	local Handlers = script.Parent.Parent.Properties.TypeHandlers
	local PropertyParser = {}
	PropertyParser.Status = {
		Ok = "Ok",
		NoValue = "NoValue",
		Invalid = "Invalid",
		Unsupported = "Unsupported",
	}
	function PropertyParser.createRegistry()
		local registry = TypeRegistry.new()
		for _, name in ipairs({ "Primitive", "Vector", "CFrame", "Color", "Sequence", "Geometry", "Miscellaneous" }) do
			require(Handlers[name]).register(registry)
		end
		return registry
	end
	function PropertyParser.parse(registry, node, ctx, info)
		local ptype = node.tag
		local handler = registry:get(ptype)
		if not handler then
			return PropertyParser.Status.Unsupported, "no handler registered for type '" .. tostring(ptype) .. "'"
		end
		local ok, value, err = pcall(handler, node, ctx, info)
		if not ok then
			return PropertyParser.Status.Invalid, "handler for '" .. ptype .. "' raised an error: " .. tostring(value)
		end
		if value == nil then
			return PropertyParser.Status.Invalid, err or "malformed value"
		end
		if value == TypeRegistry.NoValue then
			return PropertyParser.Status.NoValue, nil
		end
		return PropertyParser.Status.Ok, value
	end
	function PropertyParser.decode(registry, ctx, record, info)
		if record.Node ~= nil then
			return PropertyParser.parse(registry, record.Node, ctx, info)
		end
		if record.Unsupported ~= nil then
			return PropertyParser.Status.Unsupported, record.Unsupported
		end
		if record.Error ~= nil then
			return PropertyParser.Status.Invalid, record.Error
		end
		local value = record.Value
		if value == nil then
			return PropertyParser.Status.Invalid, "property has no value"
		end
		if value == TypeRegistry.NoValue then
			return PropertyParser.Status.NoValue, nil
		end
		if type(value) == "table" and rawget(value, "__vLoaderMarker") == "SharedString" then
			local resolved, err = SharedStrings.resolve(ctx, value.Key)
			if resolved == nil then
				return PropertyParser.Status.Invalid, err
			end
			return PropertyParser.Status.Ok, resolved
		end
		return PropertyParser.Status.Ok, value
	end
	function PropertyParser.isEmpty(record): boolean
		if record.Node ~= nil then
			return Node.trimmedText(record.Node) == "" and #record.Node.children == 0
		end
		return record.Empty == true
	end
	function PropertyParser.stringValue(record): string?
		if record.Node ~= nil then
			if record.Type == "string" then
				return Node.rawText(record.Node)
			end
			return nil
		end
		if type(record.Value) == "string" then
			return record.Value
		end
		return nil
	end
	return PropertyParser
end

-- ======================================================================
-- vLoader module: Serialization/SharedStrings
-- ======================================================================
defs["Serialization/SharedStrings"] = function(script, require)
	local Base64 = require(script.Parent.Base64)
	local Node = require(script.Parent.Parent.XML.Node)
	local SharedStrings = {}
	local KEY_ATTRIBUTES = { "md5", "hash", "key", "id" }
	type Result = {
		Values: { [string]: string },
		Errors: { string },
	}
	function SharedStrings.parse(root: Node.Node): Result
		local result: Result = { Values = {}, Errors = {} }
		local section = Node.firstChild(root, "SharedStrings")
		if not section then
			return result
		end
		for _, entry in ipairs(Node.childrenWithTag(section, "SharedString")) do
			local key: string? = nil
			for _, attribute in ipairs(KEY_ATTRIBUTES) do
				if entry.attrs[attribute] then
					key = entry.attrs[attribute]
					break
				end
			end
			if not key then
				table.insert(
					result.Errors,
					string.format("line %d: <SharedString> has no identifier attribute", entry.line or 0)
				)
				continue
			end
			local decoded, err = Base64.decode(Node.rawText(entry))
			if decoded == nil then
				table.insert(result.Errors, string.format("SharedString '%s': %s", key, err or "invalid Base64"))
				continue
			end
			result.Values[key] = decoded
		end
		return result
	end
	function SharedStrings.lookup(values: { [string]: string }, key: string): string?
		return values[(string.gsub(key, "^%s*(.-)%s*$", "%1"))]
	end
	function SharedStrings.resolve(ctx: any, key: string): (string?, string?)
		local values = ctx and ctx.SharedStrings
		local value: string? = nil
		if values then
			value = SharedStrings.lookup(values, key)
		end
		if value == nil then
			if ctx and ctx.Diagnostics then
				ctx.Diagnostics:increment("SharedStringsUnresolved")
			end
			return nil, "unresolved SharedString '" .. key .. "'"
		end
		return value, nil
	end
	return SharedStrings
end

-- ======================================================================
-- vLoader module: Serialization/Values
-- ======================================================================
defs["Serialization/Values"] = function(script, require)
	local TypeRegistry = require(script.Parent.Parent.Properties.TypeRegistry)
	local EnumParser = require(script.Parent.EnumParser)
	local Values = {}
	local tokenCache = {}
	local tokenCacheSize = 0
	local TOKEN_CACHE_LIMIT = 4096
	function Values.token(number: number)
		local cached = tokenCache[number]
		if cached then
			return cached
		end
		local deferred = TypeRegistry.deferred(function(instance, propertyName)
			return EnumParser.fromInstanceProperty(instance, propertyName, number)
		end)
		deferred.Number = number
		if tokenCacheSize < TOKEN_CACHE_LIMIT then
			tokenCacheSize += 1
			tokenCache[number] = deferred
		end
		return deferred
	end
	function Values.reference(referent: string)
		return TypeRegistry.reference(referent)
	end
	function Values.content(descriptor)
		return { __vLoaderMarker = "Content", Descriptor = descriptor }
	end
	function Values.sharedString(key: string)
		return { __vLoaderMarker = "SharedString", Key = key }
	end
	function Values.brickColor(number: number)
		local ok, color = pcall(BrickColor.new, number)
		if not ok then
			return nil, "invalid BrickColor number " .. tostring(number)
		end
		return color
	end
	function Values.color3Packed(packed: number)
		return Color3.new(
			bit32.band(bit32.rshift(packed, 16), 255) / 255,
			bit32.band(bit32.rshift(packed, 8), 255) / 255,
			bit32.band(packed, 255) / 255
		)
	end
	function Values.color3Bytes(r: number, g: number, b: number)
		return Color3.new(r / 255, g / 255, b / 255)
	end
	local function int16Problem(values: { number }, names: { string }): string?
		for index, value in ipairs(values) do
			if value ~= math.floor(value) or value < -32768 or value > 32767 then
				return "<" .. names[index] .. "> must be an int16, got " .. tostring(value)
			end
		end
		return nil
	end
	function Values.vector3int16(x: number, y: number, z: number)
		local problem = int16Problem({ x, y, z }, { "X", "Y", "Z" })
		if problem then
			return nil, problem
		end
		return Vector3int16.new(x, y, z)
	end
	function Values.vector2int16(x: number, y: number)
		local problem = int16Problem({ x, y }, { "X", "Y" })
		if problem then
			return nil, problem
		end
		return Vector2int16.new(x, y)
	end
	Values.FaceOrder = { "Right", "Top", "Back", "Left", "Bottom", "Front" }
	function Values.faces(mask: number)
		local args = {}
		for index, name in ipairs(Values.FaceOrder) do
			if bit32.band(mask, bit32.lshift(1, index - 1)) ~= 0 then
				table.insert(args, Enum.NormalId[name])
			end
		end
		return Faces.new(table.unpack(args))
	end
	local AXIS_ORDER = { "X", "Y", "Z" }
	function Values.axes(mask: number)
		local args = {}
		for index, name in ipairs(AXIS_ORDER) do
			if bit32.band(mask, bit32.lshift(1, index - 1)) ~= 0 then
				table.insert(args, Enum.Axis[name])
			end
		end
		return Axes.new(table.unpack(args))
	end
	Values.CFrameComponents = { "X", "Y", "Z", "R00", "R01", "R02", "R10", "R11", "R12", "R20", "R21", "R22" }
	function Values.cframe(v: { number })
		for index, n in ipairs(v) do
			if n ~= n or n == math.huge or n == -math.huge then
				return nil, "<" .. Values.CFrameComponents[index] .. "> must be finite"
			end
		end
		return CFrame.new(table.unpack(v))
	end
	function Values.cframeFromNumbers(x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22)
		if
			x - x == 0
			and y - y == 0
			and z - z == 0
			and r00 - r00 == 0
			and r01 - r01 == 0
			and r02 - r02 == 0
			and r10 - r10 == 0
			and r11 - r11 == 0
			and r12 - r12 == 0
			and r20 - r20 == 0
			and r21 - r21 == 0
			and r22 - r22 == 0
		then
			return CFrame.new(x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22)
		end
		return Values.cframe({ x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22 }) -- names the bad component
	end
	local function checkTimes(times: { number }): string?
		if #times < 2 then
			return "a sequence needs at least 2 keypoints, found " .. #times
		end
		if times[1] ~= 0 then
			return "first keypoint time must be 0, got " .. tostring(times[1])
		end
		if times[#times] ~= 1 then
			return "last keypoint time must be 1, got " .. tostring(times[#times])
		end
		for i = 2, #times do
			if times[i] < times[i - 1] then
				return "keypoint times must be in ascending order"
			end
		end
		return nil
	end
	function Values.numberSequence(rows)
		local times = {}
		for i, row in ipairs(rows) do
			times[i] = row[1]
		end
		local problem = checkTimes(times)
		if problem then
			return nil, problem
		end
		local keypoints = {}
		for _, row in ipairs(rows) do
			table.insert(keypoints, NumberSequenceKeypoint.new(row[1], row[2], row[3]))
		end
		local ok, result = pcall(NumberSequence.new, keypoints)
		if not ok then
			return nil, tostring(result)
		end
		return result
	end
	function Values.colorSequence(rows)
		local times = {}
		for i, row in ipairs(rows) do
			times[i] = row[1]
		end
		local problem = checkTimes(times)
		if problem then
			return nil, problem
		end
		local keypoints = {}
		for _, row in ipairs(rows) do
			table.insert(keypoints, ColorSequenceKeypoint.new(row[1], Color3.new(row[2], row[3], row[4])))
		end
		local ok, result = pcall(ColorSequence.new, keypoints)
		if not ok then
			return nil, tostring(result)
		end
		return result
	end
	function Values.numberRange(min: number, max: number)
		if min > max then
			return nil, "NumberRange minimum is greater than maximum"
		end
		return NumberRange.new(min, max)
	end
	function Values.physicalProperties(
		density,
		friction,
		elasticity,
		frictionWeight,
		elasticityWeight,
		acousticAbsorption
	)
		local ok, result
		if acousticAbsorption ~= nil then
			ok, result = pcall(
				PhysicalProperties.new,
				density,
				friction,
				elasticity,
				frictionWeight,
				elasticityWeight,
				acousticAbsorption
			)
		else
			ok, result = pcall(PhysicalProperties.new, density, friction, elasticity, frictionWeight, elasticityWeight)
		end
		if not ok then
			return nil, tostring(result)
		end
		return result
	end
	Values.DefaultFontFamily = "rbxasset://fonts/families/SourceSansPro.json"
	function Values.font(family: string?, weight, style)
		if family == nil or family == "" then
			family = Values.DefaultFontFamily
		end
		local ok, result = pcall(Font.new, family, weight or Enum.FontWeight.Regular, style or Enum.FontStyle.Normal)
		if not ok then
			return nil, tostring(result)
		end
		return result
	end
	return Values
end

-- ======================================================================
-- vLoader module: Utilities/Diagnostics
-- ======================================================================
defs["Utilities/Diagnostics"] = function(script, require)
	local Diagnostics = {}
	Diagnostics.__index = Diagnostics
	local STAT_NAMES = {
		"InstancesCreated",
		"PropertiesAssigned",
		"PropertiesSkipped",
		"PropertiesFailed",
		"ReferencesResolved",
		"ReferencesFailed",
		"SharedStringsLoaded",
		"SharedStringsUnresolved",
		"ClassesSubstituted",
	}
	function Diagnostics.new(options)
		options = options or {}
		local statistics = {}
		for _, name in ipairs(STAT_NAMES) do
			statistics[name] = 0
		end
		return setmetatable({
			Debug = options.Debug == true,
			Strict = options.Strict == true,
			Statistics = statistics,
			Warnings = {},
			Errors = {},
			UnsupportedTypes = {},
			SkippedProperties = {},
		}, Diagnostics)
	end
	function Diagnostics.format(entry): string
		local where = {}
		if entry.Class then
			table.insert(where, entry.Class)
		end
		if entry.Property then
			table.insert(where, (#where > 0 and "." or "") .. entry.Property)
		end
		local subject = table.concat(where)
		if entry.Type then
			subject ..= " (" .. entry.Type .. ")"
		end
		local owner = entry.Instance or entry.Referent
		if owner then
			subject ..= " on '" .. tostring(owner) .. "'"
		end
		local category = entry.Category and ("[" .. entry.Category .. "] ") or ""
		if subject ~= "" then
			return category .. subject .. ": " .. (entry.Message or "")
		end
		return category .. (entry.Message or "")
	end
	local function build(info, category: string, message: string)
		local entry = {}
		if info then
			for key, value in pairs(info) do
				entry[key] = value
			end
		end
		entry.Category = category
		entry.Message = message
		entry.Reason = entry.Reason or message
		return entry
	end
	function Diagnostics:log(...)
		if self.Debug then
			print("[vLoader]", ...)
		end
	end
	function Diagnostics:increment(statistic: string, amount: number?)
		self.Statistics[statistic] = (self.Statistics[statistic] or 0) + (amount or 1)
	end
	function Diagnostics:abort(entry)
		error("[vLoader] strict mode aborted loading: " .. Diagnostics.format(entry), 0)
	end
	function Diagnostics:warn(info, category: string, message: string)
		local entry = build(info, category, message)
		table.insert(self.Warnings, entry)
		if self.Debug then
			warn("[vLoader] " .. Diagnostics.format(entry))
		end
		return entry
	end
	function Diagnostics:fail(info, category: string, message: string)
		local entry = build(info, category, message)
		table.insert(self.Errors, entry)
		if self.Debug then
			warn("[vLoader] " .. Diagnostics.format(entry))
		end
		if self.Strict then
			self:abort(entry)
		end
		return entry
	end
	function Diagnostics:skip(info, category: string, message: string)
		local entry = build(info, category, message)
		table.insert(self.SkippedProperties, entry)
		self:increment("PropertiesSkipped")
		self:log("skipped " .. Diagnostics.format(entry))
		return entry
	end
	function Diagnostics:unsupported(info, message: string?)
		local entry = build(
			info,
			"UnsupportedType",
			message or ("no handler registered for type '" .. tostring(info and info.Type) .. "'")
		)
		table.insert(self.UnsupportedTypes, entry)
		self:increment("PropertiesSkipped")
		if self.Debug then
			warn("[vLoader] " .. Diagnostics.format(entry))
		end
		if self.Strict then
			self:abort(entry)
		end
		return entry
	end
	function Diagnostics:toReport()
		return {
			Success = #self.Errors == 0 and #self.UnsupportedTypes == 0,
			Statistics = table.clone(self.Statistics),
			Warnings = self.Warnings,
			Errors = self.Errors,
			UnsupportedTypes = self.UnsupportedTypes,
			SkippedProperties = self.SkippedProperties,
		}
	end
	return Diagnostics
end

-- ======================================================================
-- vLoader module: Utilities/Fields
-- ======================================================================
defs["Utilities/Fields"] = function(script, require)
	local Node = require(script.Parent.Parent.XML.Node)
	local Fields = {}
	function Fields.parseNumber(text: string?): number?
		if text == nil then
			return nil
		end
		local trimmed = string.gsub(text, "^%s*(.-)%s*$", "%1")
		if trimmed == "" then
			return nil
		end
		local upper = string.upper(trimmed)
		if upper == "INF" or upper == "+INF" then
			return math.huge
		elseif upper == "-INF" then
			return -math.huge
		elseif upper == "NAN" or upper == "-NAN" then
			return 0 / 0
		end
		if string.find(trimmed, "[xXbB_]") then
			return nil
		end
		return tonumber(trimmed)
	end
	function Fields.number(parent: Node.Node, tag: string): (number?, string?)
		local child = Node.firstChild(parent, tag)
		if not child then
			return nil, "missing <" .. tag .. "> component"
		end
		local value = Fields.parseNumber(Node.rawText(child))
		if value == nil then
			return nil, "<" .. tag .. "> is not a valid number ('" .. Node.trimmedText(child) .. "')"
		end
		return value, nil
	end
	function Fields.numbers(parent: Node.Node, tags: { string }): ({ number }?, string?)
		local out: { number } = {}
		for index, tag in ipairs(tags) do
			local value, err = Fields.number(parent, tag)
			if value == nil then
				return nil, err
			end
			out[index] = value
		end
		return out, nil
	end
	function Fields.numberList(node: Node.Node): ({ number }?, string?)
		local out: { number } = {}
		for token in string.gmatch(Node.rawText(node), "%S+") do
			local value = Fields.parseNumber(token)
			if value == nil then
				return nil, "invalid number '" .. token .. "'"
			end
			table.insert(out, value)
		end
		return out, nil
	end
	function Fields.packedInteger(node: Node.Node): (number?, string?)
		local value = Fields.parseNumber(Node.rawText(node))
		if value == nil or value ~= math.floor(value) or value < 0 or value > 4294967295 then
			return nil, "expected an unsigned 32-bit integer, got '" .. Node.trimmedText(node) .. "'"
		end
		return value, nil
	end
	return Fields
end

-- ======================================================================
-- vLoader module: Utilities/Limits
-- ======================================================================
defs["Utilities/Limits"] = function(script, require)
	local Limits = {}
	type Limits = {
		MaxInputSize: number, -- bytes of the whole file
		MaxDecompressedSize: number, -- total bytes of all chunks after decompression
		MaxChunkSize: number, -- bytes of one chunk after decompression
		MaxChunks: number, -- number of chunks in the file
		MaxInstances: number, -- instances declared by INST chunks
		MaxProperties: number, -- property values (instances x properties) across all PROP chunks
		MaxStringSize: number, -- bytes of any single length-prefixed string
		MaxDepth: number, -- hierarchy depth (a root is depth 1)
	}
	Limits.Defaults = table.freeze({
		MaxInputSize = 256 * 1024 * 1024,
		MaxDecompressedSize = 512 * 1024 * 1024,
		MaxChunkSize = 256 * 1024 * 1024,
		MaxChunks = 500000,
		MaxInstances = 5000000,
		MaxProperties = 50000000,
		MaxStringSize = 64 * 1024 * 1024,
		MaxDepth = 4096,
	})
	function Limits.resolve(overrides: any?): Limits
		local resolved: any = table.clone(Limits.Defaults)
		if overrides == nil then
			return resolved
		end
		if type(overrides) ~= "table" then
			error("[vLoader] option 'Limits' must be a table, got " .. type(overrides), 0)
		end
		for key, value in pairs(overrides) do
			if Limits.Defaults[key] == nil then
				error(("[vLoader] unknown limit '%s' in option 'Limits'"):format(tostring(key)), 0)
			end
			if type(value) ~= "number" or value ~= value or value <= 0 then
				error(
					("[vLoader] limit '%s' must be a positive number, got %s"):format(tostring(key), tostring(value)),
					0
				)
			end
			resolved[key] = value
		end
		return resolved
	end
	return Limits
end

-- ======================================================================
-- vLoader module: XML/Document
-- ======================================================================
defs["XML/Document"] = function(script, require)
	local Parser = require(script.Parent.Parser)
	local Node = require(script.Parent.Node)
	local SharedStrings = require(script.Parent.Parent.Serialization.SharedStrings)
	local XMLDocument = {}
	local function adaptItem(node)
		local properties = {}
		local propertyNode = Node.firstChild(node, "Properties")
		if propertyNode then
			for _, child in ipairs(propertyNode.children) do
				if child.tag then
					table.insert(
						properties,
						{ Name = child.attrs.name, Type = child.tag, Node = child, Line = child.line }
					)
				end
			end
		end
		return {
			Class = node.attrs.class,
			Referent = node.attrs.referent,
			Properties = properties,
			Children = {},
			Line = node.line,
			Node = node,
		}
	end
	local function adaptItems(nodes)
		local roots = {}
		local pending = {}
		for _, node in ipairs(nodes) do
			local item = adaptItem(node)
			table.insert(roots, item)
			table.insert(pending, item)
		end
		while #pending > 0 do
			local item = table.remove(pending)
			for _, childNode in ipairs(Node.childrenWithTag(item.Node, "Item")) do
				local child = adaptItem(childNode)
				table.insert(item.Children, child)
				table.insert(pending, child)
			end
		end
		return roots
	end
	function XMLDocument.read(xml: string)
		if type(xml) ~= "string" then
			return nil, "input must be a string containing RBXMX XML, got " .. type(xml)
		end
		local document, err = Parser.parse(xml)
		if not document then
			return nil, err
		end
		local root = document.children[1]
		if root.tag ~= "roblox" then
			return nil, string.format("not an RBXMX file: root element is <%s>, expected <roblox>", tostring(root.tag))
		end
		local issues = {}
		local version = root.attrs.version
		if version ~= nil and version ~= "4" then
			table.insert(
				issues,
				{
					Severity = "Warning",
					Message = "unexpected <roblox> version '" .. version .. "' (expected 4); loading may be incomplete",
				}
			)
		end
		if version == nil then
			table.insert(issues, { Severity = "Warning", Message = "<roblox> element has no version attribute" })
		end
		return {
			Format = "xml",
			Document = document,
			Root = root,
			Version = version,
			Items = adaptItems(Node.childrenWithTag(root, "Item")),
			SharedStrings = SharedStrings.parse(root),
			Issues = issues,
		},
			nil
	end
	return XMLDocument
end

-- ======================================================================
-- vLoader module: XML/Entities
-- ======================================================================
defs["XML/Entities"] = function(script, require)
	local Entities = {}
	local NAMED: { [string]: string } = {
		amp = "&",
		lt = "<",
		gt = ">",
		quot = '"',
		apos = "'",
	}
	local function codepointToUtf8(cp: number): string?
		if cp < 0 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then
			return nil
		end
		return utf8.char(cp)
	end
	function Entities.decode(text: string): (string?, string?)
		if not string.find(text, "&", 1, true) then
			return text, nil
		end
		local out: { string } = {}
		local i = 1
		local n = #text
		while i <= n do
			local amp = string.find(text, "&", i, true)
			if not amp then
				table.insert(out, string.sub(text, i))
				break
			end
			if amp > i then
				table.insert(out, string.sub(text, i, amp - 1))
			end
			local semi = string.find(text, ";", amp + 1, true)
			local body = semi and string.sub(text, amp + 1, semi - 1)
			if not body or string.find(body, "[&%s]") then
				return nil, "unescaped '&' in text"
			end
			local replacement = NAMED[body]
			if not replacement then
				local hex = string.match(body, "^#[xX](%x+)$")
				local dec = string.match(body, "^#(%d+)$")
				local cp: number? = nil
				if hex then
					cp = tonumber(hex, 16)
				elseif dec then
					cp = tonumber(dec, 10)
				end
				if cp then
					replacement = codepointToUtf8(cp)
				end
			end
			if not replacement then
				return nil, "invalid or unsupported entity '&" .. body .. ";'"
			end
			table.insert(out, replacement)
			i = (semi :: number) + 1
		end
		return table.concat(out), nil
	end
	function Entities.encode(text: string): string
		return (
			string.gsub(text, "[&<>\"']", function(c)
				if c == "&" then
					return "&amp;"
				elseif c == "<" then
					return "&lt;"
				elseif c == ">" then
					return "&gt;"
				elseif c == '"' then
					return "&quot;"
				else
					return "&apos;"
				end
			end)
		)
	end
	return Entities
end

-- ======================================================================
-- vLoader module: XML/Node
-- ======================================================================
defs["XML/Node"] = function(script, require)
	type Node = {
		tag: string?, -- nil for text nodes
		attrs: { [string]: string },
		children: { Node },
		text: string?, -- only set on text nodes
		cdata: boolean?, -- true when a text node came from a CDATA section
		line: number?, -- 1-based source line, for diagnostics
	}
	local Node = {}
	Node.EMPTY_ATTRS = (table.freeze({}) :: any) :: { [string]: string }
	Node.EMPTY_CHILDREN = (table.freeze({}) :: any) :: { Node }
	function Node.element(tag: string, attrs: { [string]: string }?, line: number?): Node
		return { tag = tag, attrs = attrs or Node.EMPTY_ATTRS, children = {}, line = line }
	end
	function Node.text(text: string, line: number?): Node
		return { tag = nil, attrs = Node.EMPTY_ATTRS, children = Node.EMPTY_CHILDREN, text = text, line = line }
	end
	function Node.isText(node: Node): boolean
		return node.tag == nil
	end
	function Node.firstChild(node: Node, tag: string): Node?
		for _, child in ipairs(node.children) do
			if child.tag == tag then
				return child
			end
		end
		return nil
	end
	function Node.childrenWithTag(node: Node, tag: string): { Node }
		local out = {}
		for _, child in ipairs(node.children) do
			if child.tag == tag then
				table.insert(out, child)
			end
		end
		return out
	end
	function Node.rawText(node: Node): string
		local children = node.children
		local count = #children
		if count == 0 then
			return ""
		elseif count == 1 then
			local only = children[1]
			if only.tag == nil and only.text then
				return only.text
			end
			return ""
		end
		local parts = {}
		for _, child in ipairs(children) do
			if child.tag == nil and child.text then
				table.insert(parts, child.text)
			end
		end
		return table.concat(parts)
	end
	function Node.trimmedText(node: Node): string
		return (string.gsub(Node.rawText(node), "^%s*(.-)%s*$", "%1"))
	end
	function Node.childText(node: Node, tag: string): string?
		local child = Node.firstChild(node, tag)
		if child then
			return Node.trimmedText(child)
		end
		return nil
	end
	return Node
end

-- ======================================================================
-- vLoader module: XML/Parser
-- ======================================================================
defs["XML/Parser"] = function(script, require)
	local Entities = require(script.Parent.Entities)
	local Node = require(script.Parent.Node)
	type Node = Node.Node
	local Parser = {}
	local function readName(source: string, position: number, limit: number): (string?, number)
		if position >= limit then
			return nil, position
		end
		local _, last = string.find(source, "^[A-Za-z_:][A-Za-z0-9_:%.%-]*", position)
		if not last then
			return nil, position
		end
		if last >= limit then
			last = limit - 1
		end
		return string.sub(source, position, last), last + 1
	end
	local function skipWhitespace(source: string, position: number, limit: number): number
		if position >= limit then
			return position
		end
		local _, last = string.find(source, "^[ \t\r\n]*", position)
		local nextPosition = (last :: number) + 1
		if nextPosition > limit then
			return limit
		end
		return nextPosition
	end
	local function fail(line: number, message: string): (nil, string)
		return nil, string.format("XML error at line %d: %s", line, message)
	end
	local function lineAtRange(source: string, first: number, position: number, baseLine: number): number
		local line = baseLine
		local cursor = first
		while true do
			local nl = string.find(source, "\n", cursor, true)
			if not nl or nl >= position then
				break
			end
			line += 1
			cursor = nl + 1
		end
		return line
	end
	local function parseAttributes(
		source: string,
		position: number,
		finish: number,
		tagStart: number,
		tagLine: number
	): ({ [string]: string }?, string?)
		local attrs: { [string]: string }? = nil -- created by the first attribute
		local i = position
		local function attributeError(at: number, message: string): (nil, string)
			return nil, string.format("XML error at line %d: %s", lineAtRange(source, tagStart, at, tagLine), message)
		end
		while true do
			i = skipWhitespace(source, i, finish)
			if i >= finish then
				break
			end
			local name, nameEnd = readName(source, i, finish)
			if not name then
				return attributeError(i, "invalid attribute name")
			end
			i = nameEnd
			i = skipWhitespace(source, i, finish)
			if i >= finish or string.byte(source, i) ~= 61 then
				return attributeError(i, string.format("attribute '%s' has no value", name))
			end
			i += 1
			i = skipWhitespace(source, i, finish)
			local quoteByte = string.byte(source, i)
			if quoteByte ~= 34 and quoteByte ~= 39 then
				return attributeError(i, string.format("attribute '%s' value must be quoted", name))
			end
			local quote = if quoteByte == 34 then '"' else "'"
			local close = string.find(source, quote, i + 1, true)
			if not close or close >= finish then
				return attributeError(i, string.format("unterminated value for attribute '%s'", name))
			end
			local lessThan = string.find(source, "<", i + 1, true)
			if lessThan and lessThan < close then
				return attributeError(i, string.format("'<' is not allowed in attribute '%s'", name))
			end
			local raw = string.sub(source, i + 1, close - 1)
			local value, err = Entities.decode(raw)
			if not value then
				return attributeError(i, string.format("attribute '%s': %s", name, err or "bad entity"))
			end
			if attrs ~= nil and attrs[name] ~= nil then
				return attributeError(i, string.format("duplicate attribute '%s'", name))
			end
			if attrs == nil then
				attrs = {}
			end
			attrs[name] = value
			i = close + 1
		end
		return attrs or Node.EMPTY_ATTRS, nil
	end
	local function findTagEnd(source: string, position: number): number?
		local i = position
		local n = #source
		local quote: number? = nil
		while i <= n do
			local byte = string.byte(source, i)
			if quote then
				if byte == quote then
					quote = nil
				end
			elseif byte == 34 or byte == 39 then
				quote = byte
			elseif byte == 62 then
				return i
			end
			i += 1
		end
		return nil
	end
	local function findDoctypeEnd(source: string, position: number): number?
		local i = position
		local n = #source
		local quote: number? = nil
		local bracketDepth = 0
		while i <= n do
			local byte = string.byte(source, i)
			if quote then
				if byte == quote then
					quote = nil
				end
			elseif byte == 34 or byte == 39 then
				quote = byte
			elseif byte == 60 and string.sub(source, i, i + 3) == "<!--" then
				local close = string.find(source, "-->", i + 4, true)
				if not close then
					return nil
				end
				i = close + 3
				continue
			elseif byte == 91 then
				bracketDepth += 1
			elseif byte == 93 and bracketDepth > 0 then
				bracketDepth -= 1
			elseif byte == 62 and bracketDepth == 0 then
				return i
			end
			i += 1
		end
		return nil
	end
	local function stripInsignificantWhitespace(node: Node)
		local children = node.children
		local hasElement, hasBlank = false, false
		for _, child in ipairs(children) do
			if child.tag ~= nil then
				hasElement = true
			elseif not child.cdata and not string.find(child.text or "", "%S") then
				hasBlank = true
			end
		end
		if not (hasElement and hasBlank) then
			return
		end
		local kept: { Node } = {}
		for _, child in ipairs(children) do
			if child.tag ~= nil or child.cdata or string.find(child.text or "", "%S") then
				table.insert(kept, child)
			end
		end
		node.children = kept
	end
	function Parser.parse(source: string): (Node?, string?)
		if type(source) ~= "string" then
			return nil, "XML error: input must be a string"
		end
		if string.sub(source, 1, 3) == "\239\187\191" then
			source = string.sub(source, 4)
		end
		local document = Node.element("#document", nil, 1)
		local stack: { Node } = { document }
		local elementSeen: { boolean } = {} -- elementSeen[depth]: that open element already has an element child
		local i = 1
		local n = #source
		local line = 1
		local function advance(to: number)
			local cursor = i
			while true do
				local nl = string.find(source, "\n", cursor, true)
				if not nl or nl >= to then
					break
				end
				line += 1
				cursor = nl + 1
			end
			i = to
		end
		while i <= n do
			local top = stack[#stack]
			local lt = string.find(source, "<", i, true)
			if lt ~= i then
				local stop = (lt or (n + 1)) - 1
				local raw = string.sub(source, i, stop)
				if #stack == 1 then
					if not string.match(raw, "^%s*$") then
						return fail(line, "text outside of the root element")
					end
				elseif elementSeen[#stack] and not string.find(raw, "%S") then
				else
					local text, err = Entities.decode(raw)
					if not text then
						return fail(line, err or "bad entity")
					end
					table.insert(top.children, Node.text(text, line))
				end
				advance(stop + 1)
				continue
			end
			local b2 = string.byte(source, i + 1)
			local b3 = string.byte(source, i + 2)
			if string.sub(source, i, i + 3) == "<!--" then
				local close = string.find(source, "-->", i + 4, true)
				if not close then
					return fail(line, "unterminated comment")
				end
				advance(close + 3)
			elseif string.sub(source, i, i + 8) == "<![CDATA[" then
				if #stack == 1 then
					return fail(line, "CDATA outside of the root element")
				end
				local close = string.find(source, "]]>", i + 9, true)
				if not close then
					return fail(line, "unterminated CDATA section")
				end
				local textNode = Node.text(string.sub(source, i + 9, close - 1), line)
				textNode.cdata = true
				table.insert(top.children, textNode)
				advance(close + 3)
			elseif b2 == 63 then
				local close = string.find(source, "?>", i + 2, true)
				if not close then
					return fail(line, "unterminated processing instruction")
				end
				advance(close + 2)
			elseif string.sub(source, i, i + 8) == "<!DOCTYPE" then
				local close = findDoctypeEnd(source, i + 9)
				if not close then
					return fail(line, "unterminated DOCTYPE")
				end
				advance(close + 1)
			elseif b2 == 47 then
				local name, nameEnd = readName(source, i + 2, n + 1)
				if not name then
					return fail(line, "malformed closing tag")
				end
				local cursor = nameEnd
				cursor = skipWhitespace(source, cursor, n + 1)
				local closeEnd = cursor
				if string.byte(source, closeEnd) ~= 62 then
					return fail(line, "malformed closing tag '</" .. name .. "'")
				end
				if #stack == 1 then
					return fail(line, "unexpected closing tag '</" .. name .. ">' with no open element")
				end
				if top.tag ~= name then
					return fail(
						line,
						string.format(
							"mismatched closing tag: expected '</%s>' (opened at line %d) but found '</%s>'",
							top.tag :: string,
							top.line or 0,
							name
						)
					)
				end
				stripInsignificantWhitespace(top)
				elementSeen[#stack] = nil
				stack[#stack] = nil
				advance(closeEnd + 1)
			else
				local name, nameEnd = readName(source, i + 1, n + 1)
				if not name then
					return fail(line, "invalid tag name")
				end
				local tagEnd = findTagEnd(source, nameEnd)
				if not tagEnd then
					return fail(line, "unterminated tag '<" .. name .. "'")
				end
				local selfClosing = string.byte(source, tagEnd - 1) == 47
				local attrEnd = if selfClosing then tagEnd - 1 else tagEnd
				local attrs, err = parseAttributes(source, nameEnd, attrEnd, i, line)
				if not attrs then
					return nil, err
				end
				if #stack == 1 and #document.children > 0 then
					return fail(line, "multiple root elements")
				end
				local element = Node.element(name, attrs, line)
				table.insert(top.children, element)
				elementSeen[#stack] = true
				if not selfClosing then
					table.insert(stack, element)
				end
				advance(tagEnd + 1)
			end
		end
		if #stack > 1 then
			local open = stack[#stack]
			return nil,
				string.format(
					"XML error: element '<%s>' opened at line %d was never closed",
					open.tag :: string,
					open.line or 0
				)
		end
		if #document.children == 0 then
			return nil, "XML error: document is empty"
		end
		return document, nil
	end
	return Parser
end

-- ======================================================================
-- Lua VM module: VM
-- ======================================================================
defs["VM"] = function(script, require)
	--# selene: allow(incorrect_standard_library_use)
	--[[
	Credit to einsteinK.
	Credit to Stravant for LBI.
	Credit to ccuser44 for proto conversion.

	Credit to the creators of all the other modules used in this.
	
	Sceleratis was here and decided modify some things.
	
	einsteinK was here again to fix a bug in LBI for if-statements
--]]

	local PROTO_CONVERT = true -- If proto conversion is used instead of serialise->deserialise
	local DEPENDENCIES = {
		"FiOne",
		"LuaK",
		"LuaP",
		"LuaU",
		"LuaX",
		"LuaY",
		"LuaZ",
		"VirtualEnv",
	}

	local luaX = require(script and script.LuaX or "LuaX")
	local luaY = require(script and script.LuaY or "LuaY")
	local luaZ = require(script and script.LuaZ or "LuaZ")
	local luaU = require(script and script.LuaU or "LuaU")
	local fiOne = require(script and script.FiOne or "FiOne")
	local getvenv = require(script and script.VirtualEnv or "VirtualEnv")

	local function to1BasedIndex(tbl)
		local tbl = table.move(tbl, 0, #tbl + (tbl[0] and 1 or 0), 1)
		tbl[0] = nil

		return tbl
	end

	local function protoConvert(proto, opRemap, opType, opMode)
		local const = table.create(#proto.k + 1)
		proto.code, proto.lines, proto.subs =
			to1BasedIndex(proto.code), to1BasedIndex(proto.lineinfo), to1BasedIndex(proto.p)
		proto.lineinfo, proto.p = nil, nil
		proto.max_stack, proto.maxstacksize = proto.maxstacksize, nil
		proto.num_param, proto.numparams = proto.numparams, nil
		proto.num_upval, proto.sizeupvalues = proto.sizeupvalues, nil
		proto.sizecode, proto.sizek, proto.sizelineinfo, proto.sizelocvars, proto.sizep, proto.nups =
			nil, nil, nil, nil, nil, nil -- Clean up garbage values

		for i, v in to1BasedIndex(proto.k) do
			const[i] = v.value
		end

		proto.const, proto.k = const, nil

		for i, v in proto.code do
			local op = v.OP
			v.op, v.OP = opRemap[op], nil
			local regType = opType[op]
			local mode = opMode[op]

			if regType == "ABC" then
				v.is_KB = mode.b == "OpArgK" and v.B > 0xFF -- post process optimization
				v.is_KC = mode.c == "OpArgK" and v.C > 0xFF

				if op == 10 then -- decode NEWTABLE array size, store it as constant value
					local e = bit32.band(bit32.rshift(v.B, 3), 31)
					if e == 0 then
						v.const = v.B
					else
						v.const = bit32.lshift(bit32.band(v.B, 7) + 8, e - 1)
					end
				end
			elseif regType == "ABx" then
				v.is_K = mode.b == "OpArgK"
			elseif regType == "AsBx" then
				v.sBx, v.Bx = v.Bx - 131071, nil -- Fix for signed registers being treated as unsigned 18 bit registers
			end

			if v.is_K then
				v.const = proto.const[v.Bx + 1] -- offset for 1 based index
			else
				if v.is_KB then
					v.const_B = proto.const[v.B - 0xFF]
				end

				if v.is_KC then
					v.const_C = proto.const[v.C - 0xFF]
				end
			end
		end

		for _, v in proto.subs do
			protoConvert(v, opRemap, opType, opMode)
		end
	end

	luaX:init()
	script = nil
	local LuaState = {}

	return function(str, env)
		local f, writer, buff
		local name = (env and type(env.script) == "userdata") and env.script:GetFullName()
		local ran, error = xpcall(function()
			local zio = assert(luaZ:init(luaZ:make_getS(str), nil), "Failed to get buffered stream")
			local func = luaY:parser(LuaState, zio, nil, name or "::Adonis::Loadstring::")

			if PROTO_CONVERT and env ~= "LuaC" then
				protoConvert(func, fiOne.OPCODE_RM, fiOne.OPCODE_T, fiOne.OPCODE_M)
				f = fiOne.wrap_state(func, env or getvenv())
			else
				writer, buff = luaU:make_setS()
				luaU:dump(LuaState, func, writer, buff)
				f = fiOne.wrap_state(fiOne.bc_to_state(buff.data), env ~= "LuaC" and env or getvenv())
			end
		end, function(err)
			return `{err}\n\n--- Loadstring Stacktrace Begin --- \n{debug.traceback("", 2)}\n--- Loadstring Stacktrace End --- \n`
		end)

		if ran then
			return f, buff and buff.data
		else
			return nil, error
		end
	end
end

-- ======================================================================
-- Lua VM module: VM/LuaK
-- ======================================================================
defs["VM/LuaK"] = function(script, require)
	--# selene: allow(incorrect_standard_library_use, multiple_statements, shadowing, unused_variable, empty_if, divide_by_zero, unbalanced_assignments)
	--[[--------------------------------------------------------------------

  lcode.lua
  Lua 5 code generator in Lua
  This file is part of Yueliang.

  Copyright (c) 2005-2007 Kein-Hong Man <khman@users.sf.net>
  The COPYRIGHT file describes the conditions
  under which this software may be distributed.

  See the ChangeLog for more information.

----------------------------------------------------------------------]]

	--[[--------------------------------------------------------------------
-- Notes:
-- * one function manipulate a pointer argument with a simple data type
--   (can't be emulated by a table, ambiguous), now returns that value:
--   luaK:concat(fs, l1, l2)
-- * luaM_growvector uses the faux luaY:growvector, for limit checking
-- * some function parameters changed to boolean, additional code
--   translates boolean back to 1/0 for instruction fields
--
-- Not implemented:
-- * NOTE there is a failed assert in luaK:addk, a porting problem
--
-- Added:
-- * constant MAXSTACK from llimits.h
-- * luaK:ttisnumber(o) (from lobject.h)
-- * luaK:nvalue(o) (from lobject.h)
-- * luaK:setnilvalue(o) (from lobject.h)
-- * luaK:setnvalue(o, x) (from lobject.h)
-- * luaK:setbvalue(o, x) (from lobject.h)
-- * luaK:sethvalue(o, x) (from lobject.h), parameter L deleted
-- * luaK:setsvalue(o, x) (from lobject.h), parameter L deleted
-- * luaK:numadd, luaK:numsub, luaK:nummul, luaK:numdiv, luaK:nummod,
--   luaK:numpow, luaK:numunm, luaK:numisnan (from luaconf.h)
-- * copyexp(e1, e2) added in luaK:posfix to copy expdesc struct
--
-- Changed in 5.1.x:
-- * enum BinOpr has a new entry, OPR_MOD
-- * enum UnOpr has a new entry, OPR_LEN
-- * binopistest, unused in 5.0.x, has been deleted
-- * macro setmultret is new
-- * functions isnumeral, luaK_ret, boolK are new
-- * funcion nilK was named nil_constant in 5.0.x
-- * function interface changed: need_value, patchtestreg, concat
-- * TObject now a TValue
-- * functions luaK_setreturns, luaK_setoneret are new
-- * function luaK:setcallreturns deleted, to be replaced by:
--   luaK:setmultret, luaK:ret, luaK:setreturns, luaK:setoneret
-- * functions constfolding, codearith, codecomp are new
-- * luaK:codebinop has been deleted
-- * function luaK_setlist is new
-- * OPR_MULT renamed to OPR_MUL
----------------------------------------------------------------------]]

	-- requires luaP, luaX, luaY
	local luaY
	local luaK = {}
	local luaP = require(script.Parent.LuaP)
	local luaX = require(script.Parent.LuaX)

	------------------------------------------------------------------------
	-- constants used by code generator
	------------------------------------------------------------------------
	-- maximum stack for a Lua function
	luaK.MAXSTACK = 250 -- (from llimits.h)

	--[[--------------------------------------------------------------------
-- other functions
----------------------------------------------------------------------]]

	------------------------------------------------------------------------
	-- emulation of TValue macros (these are from lobject.h)
	-- * TValue is a table since lcode passes references around
	-- * tt member field removed, using Lua's type() instead
	-- * for setsvalue, sethvalue, parameter L (deleted here) in lobject.h
	--   is used in an assert for testing, see checkliveness(g,obj)
	------------------------------------------------------------------------
	function luaK:ttisnumber(o)
		if o then
			return type(o.value) == "number"
		else
			return false
		end
	end
	function luaK:nvalue(o)
		return o.value
	end
	function luaK:setnilvalue(o)
		o.value = nil
	end
	function luaK:setsvalue(o, x)
		o.value = x
	end
	luaK.setnvalue = luaK.setsvalue
	luaK.sethvalue = luaK.setsvalue
	luaK.setbvalue = luaK.setsvalue

	------------------------------------------------------------------------
	-- The luai_num* macros define the primitive operations over numbers.
	-- * this is not the entire set of primitive operations from luaconf.h
	-- * used in luaK:constfolding()
	------------------------------------------------------------------------
	function luaK:numadd(a, b)
		return a + b
	end
	function luaK:numsub(a, b)
		return a - b
	end
	function luaK:nummul(a, b)
		return a * b
	end
	function luaK:numdiv(a, b)
		return a / b
	end
	function luaK:nummod(a, b)
		return a % b
	end
	-- ((a) - floor((a)/(b))*(b)) /* actual, for reference */
	function luaK:numpow(a, b)
		return a ^ b
	end
	function luaK:numunm(a)
		return -a
	end
	function luaK:numisnan(a)
		return not a == a
	end
	-- a NaN cannot equal another NaN

	--[[--------------------------------------------------------------------
-- code generator functions
----------------------------------------------------------------------]]

	------------------------------------------------------------------------
	-- Marks the end of a patch list. It is an invalid value both as an absolute
	-- address, and as a list link (would link an element to itself).
	------------------------------------------------------------------------
	luaK.NO_JUMP = -1

	------------------------------------------------------------------------
	-- grep "ORDER OPR" if you change these enums
	------------------------------------------------------------------------
	luaK.BinOpr = {
		OPR_ADD = 0,
		OPR_SUB = 1,
		OPR_MUL = 2,
		OPR_DIV = 3,
		OPR_MOD = 4,
		OPR_POW = 5,
		OPR_CONCAT = 6,
		OPR_NE = 7,
		OPR_EQ = 8,
		OPR_LT = 9,
		OPR_LE = 10,
		OPR_GT = 11,
		OPR_GE = 12,
		OPR_AND = 13,
		OPR_OR = 14,
		OPR_NOBINOPR = 15,
	}

	-- * UnOpr is used by luaK:prefix's op argument, but not directly used
	--   because the function receives the symbols as strings, e.g. "OPR_NOT"
	luaK.UnOpr = {
		OPR_MINUS = 0,
		OPR_NOT = 1,
		OPR_LEN = 2,
		OPR_NOUNOPR = 3,
	}

	------------------------------------------------------------------------
	-- returns the instruction object for given e (expdesc), was a macro
	------------------------------------------------------------------------
	function luaK:getcode(fs, e)
		return fs.f.code[e.info]
	end

	------------------------------------------------------------------------
	-- codes an instruction with a signed Bx (sBx) field, was a macro
	-- * used in luaK:jump(), (lparser) luaY:forbody()
	------------------------------------------------------------------------
	function luaK:codeAsBx(fs, o, A, sBx)
		return self:codeABx(fs, o, A, sBx + luaP.MAXARG_sBx)
	end

	------------------------------------------------------------------------
	-- set the expdesc e instruction for multiple returns, was a macro
	------------------------------------------------------------------------
	function luaK:setmultret(fs, e)
		self:setreturns(fs, e, luaY.LUA_MULTRET)
	end

	------------------------------------------------------------------------
	-- there is a jump if patch lists are not identical, was a macro
	-- * used in luaK:exp2reg(), luaK:exp2anyreg(), luaK:exp2val()
	------------------------------------------------------------------------
	function luaK:hasjumps(e)
		return e.t ~= e.f
	end

	------------------------------------------------------------------------
	-- true if the expression is a constant number (for constant folding)
	-- * used in constfolding(), infix()
	------------------------------------------------------------------------
	function luaK:isnumeral(e)
		return e.k == "VKNUM" and e.t == self.NO_JUMP and e.f == self.NO_JUMP
	end

	------------------------------------------------------------------------
	-- codes loading of nil, optimization done if consecutive locations
	-- * used in luaK:discharge2reg(), (lparser) luaY:adjust_assign()
	------------------------------------------------------------------------
	function luaK:_nil(fs, from, n)
		if fs.pc > fs.lasttarget then -- no jumps to current position?
			if fs.pc == 0 then -- function start?
				if from >= fs.nactvar then
					return -- positions are already clean
				end
			else
				local previous = fs.f.code[fs.pc - 1]
				if luaP:GET_OPCODE(previous) == "OP_LOADNIL" then
					local pfrom = luaP:GETARG_A(previous)
					local pto = luaP:GETARG_B(previous)
					if pfrom <= from and from <= pto + 1 then -- can connect both?
						if from + n - 1 > pto then
							luaP:SETARG_B(previous, from + n - 1)
						end
						return
					end
				end
			end
		end
		self:codeABC(fs, "OP_LOADNIL", from, from + n - 1, 0) -- else no optimization
	end

	------------------------------------------------------------------------
	--
	-- * used in multiple locations
	------------------------------------------------------------------------
	function luaK:jump(fs)
		local jpc = fs.jpc -- save list of jumps to here
		fs.jpc = self.NO_JUMP
		local j = self:codeAsBx(fs, "OP_JMP", 0, self.NO_JUMP)
		j = self:concat(fs, j, jpc) -- keep them on hold
		return j
	end

	------------------------------------------------------------------------
	-- codes a RETURN instruction
	-- * used in luaY:close_func(), luaY:retstat()
	------------------------------------------------------------------------
	function luaK:ret(fs, first, nret)
		self:codeABC(fs, "OP_RETURN", first, nret + 1, 0)
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:jumponcond(), luaK:codecomp()
	------------------------------------------------------------------------
	function luaK:condjump(fs, op, A, B, C)
		self:codeABC(fs, op, A, B, C)
		return self:jump(fs)
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:patchlistaux(), luaK:concat()
	------------------------------------------------------------------------
	function luaK:fixjump(fs, pc, dest)
		local jmp = fs.f.code[pc]
		local offset = dest - (pc + 1)
		assert(dest ~= self.NO_JUMP)
		if math.abs(offset) > luaP.MAXARG_sBx then
			luaX:syntaxerror(fs.ls, "control structure too long")
		end
		luaP:SETARG_sBx(jmp, offset)
	end

	------------------------------------------------------------------------
	-- returns current 'pc' and marks it as a jump target (to avoid wrong
	-- optimizations with consecutive instructions not in the same basic block).
	-- * used in multiple locations
	-- * fs.lasttarget tested only by luaK:_nil() when optimizing OP_LOADNIL
	------------------------------------------------------------------------
	function luaK:getlabel(fs)
		fs.lasttarget = fs.pc
		return fs.pc
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:need_value(), luaK:removevalues(), luaK:patchlistaux(),
	--   luaK:concat()
	------------------------------------------------------------------------
	function luaK:getjump(fs, pc)
		local offset = luaP:GETARG_sBx(fs.f.code[pc])
		if offset == self.NO_JUMP then -- point to itself represents end of list
			return self.NO_JUMP -- end of list
		else
			return (pc + 1) + offset -- turn offset into absolute position
		end
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:need_value(), luaK:patchtestreg(), luaK:invertjump()
	------------------------------------------------------------------------
	function luaK:getjumpcontrol(fs, pc)
		local pi = fs.f.code[pc]
		local ppi = fs.f.code[pc - 1]
		if pc >= 1 and luaP:testTMode(luaP:GET_OPCODE(ppi)) ~= 0 then
			return ppi
		else
			return pi
		end
	end

	------------------------------------------------------------------------
	-- check whether list has any jump that do not produce a value
	-- (or produce an inverted value)
	-- * return value changed to boolean
	-- * used only in luaK:exp2reg()
	------------------------------------------------------------------------
	function luaK:need_value(fs, list)
		while list ~= self.NO_JUMP do
			local i = self:getjumpcontrol(fs, list)
			if luaP:GET_OPCODE(i) ~= "OP_TESTSET" then
				return true
			end
			list = self:getjump(fs, list)
		end
		return false -- not found
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:removevalues(), luaK:patchlistaux()
	------------------------------------------------------------------------
	function luaK:patchtestreg(fs, node, reg)
		local i = self:getjumpcontrol(fs, node)
		if luaP:GET_OPCODE(i) ~= "OP_TESTSET" then
			return false -- cannot patch other instructions
		end
		if reg ~= luaP.NO_REG and reg ~= luaP:GETARG_B(i) then
			luaP:SETARG_A(i, reg)
		else -- no register to put value or register already has the value
			-- due to use of a table as i, i cannot be replaced by another table
			-- so the following is required; there is no change to ARG_C
			luaP:SET_OPCODE(i, "OP_TEST")
			local b = luaP:GETARG_B(i)
			luaP:SETARG_A(i, b)
			luaP:SETARG_B(i, 0)
			-- *i = CREATE_ABC(OP_TEST, GETARG_B(*i), 0, GETARG_C(*i)); /* C */
		end
		return true
	end

	------------------------------------------------------------------------
	--
	-- * used only in luaK:codenot()
	------------------------------------------------------------------------
	function luaK:removevalues(fs, list)
		while list ~= self.NO_JUMP do
			self:patchtestreg(fs, list, luaP.NO_REG)
			list = self:getjump(fs, list)
		end
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:dischargejpc(), luaK:patchlist(), luaK:exp2reg()
	------------------------------------------------------------------------
	function luaK:patchlistaux(fs, list, vtarget, reg, dtarget)
		while list ~= self.NO_JUMP do
			local _next = self:getjump(fs, list)
			if self:patchtestreg(fs, list, reg) then
				self:fixjump(fs, list, vtarget)
			else
				self:fixjump(fs, list, dtarget) -- jump to default target
			end
			list = _next
		end
	end

	------------------------------------------------------------------------
	--
	-- * used only in luaK:code()
	------------------------------------------------------------------------
	function luaK:dischargejpc(fs)
		self:patchlistaux(fs, fs.jpc, fs.pc, luaP.NO_REG, fs.pc)
		fs.jpc = self.NO_JUMP
	end

	------------------------------------------------------------------------
	--
	-- * used in (lparser) luaY:whilestat(), luaY:repeatstat(), luaY:forbody()
	------------------------------------------------------------------------
	function luaK:patchlist(fs, list, target)
		if target == fs.pc then
			self:patchtohere(fs, list)
		else
			assert(target < fs.pc)
			self:patchlistaux(fs, list, target, luaP.NO_REG, target)
		end
	end

	------------------------------------------------------------------------
	--
	-- * used in multiple locations
	------------------------------------------------------------------------
	function luaK:patchtohere(fs, list)
		self:getlabel(fs)
		fs.jpc = self:concat(fs, fs.jpc, list)
	end

	------------------------------------------------------------------------
	-- * l1 was a pointer, now l1 is returned and callee assigns the value
	-- * used in multiple locations
	------------------------------------------------------------------------
	function luaK:concat(fs, l1, l2)
		if l2 == self.NO_JUMP then
			return l1
		elseif l1 == self.NO_JUMP then
			return l2
		else
			local list = l1
			local _next = self:getjump(fs, list)
			while _next ~= self.NO_JUMP do -- find last element
				list = _next
				_next = self:getjump(fs, list)
			end
			self:fixjump(fs, list, l2)
		end
		return l1
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:reserveregs(), (lparser) luaY:forlist()
	------------------------------------------------------------------------
	function luaK:checkstack(fs, n)
		local newstack = fs.freereg + n
		if newstack > fs.f.maxstacksize then
			if newstack >= self.MAXSTACK then
				luaX:syntaxerror(fs.ls, "function or expression too complex")
			end
			fs.f.maxstacksize = newstack
		end
	end

	------------------------------------------------------------------------
	--
	-- * used in multiple locations
	------------------------------------------------------------------------
	function luaK:reserveregs(fs, n)
		self:checkstack(fs, n)
		fs.freereg = fs.freereg + n
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:freeexp(), luaK:dischargevars()
	------------------------------------------------------------------------
	function luaK:freereg(fs, reg)
		if not luaP:ISK(reg) and reg >= fs.nactvar then
			fs.freereg = fs.freereg - 1
			assert(reg == fs.freereg)
		end
	end

	------------------------------------------------------------------------
	--
	-- * used in multiple locations
	------------------------------------------------------------------------
	function luaK:freeexp(fs, e)
		if e.k == "VNONRELOC" then
			self:freereg(fs, e.info)
		end
	end

	------------------------------------------------------------------------
	-- * TODO NOTE implementation is not 100% correct, since the assert fails
	-- * luaH_set, setobj deleted; direct table access used instead
	-- * used in luaK:stringK(), luaK:numberK(), luaK:boolK(), luaK:nilK()
	------------------------------------------------------------------------
	function luaK:addk(fs, k, v)
		local L = fs.L
		local idx = fs.h[k.value]
		--TValue *idx = luaH_set(L, fs->h, k); /* C */
		local f = fs.f
		if self:ttisnumber(idx) then
			--TODO this assert currently FAILS (last tested for 5.0.2)
			--assert(fs.f.k[self:nvalue(idx)] == v)
			--assert(luaO_rawequalObj(&fs->f->k[cast_int(nvalue(idx))], v)); /* C */
			return self:nvalue(idx)
		else -- constant not found; create a new entry
			idx = {}
			self:setnvalue(idx, fs.nk)
			fs.h[k.value] = idx
			-- setnvalue(idx, cast_num(fs->nk)); /* C */
			luaY:growvector(L, f.k, fs.nk, f.sizek, nil, luaP.MAXARG_Bx, "constant table overflow")
			-- loop to initialize empty f.k positions not required
			f.k[fs.nk] = v
			-- setobj(L, &f->k[fs->nk], v); /* C */
			-- luaC_barrier(L, f, v); /* GC */
			local nk = fs.nk
			fs.nk = fs.nk + 1
			return nk
		end
	end

	------------------------------------------------------------------------
	-- creates and sets a string object
	-- * used in (lparser) luaY:codestring(), luaY:singlevar()
	------------------------------------------------------------------------
	function luaK:stringK(fs, s)
		local o = {} -- TValue
		self:setsvalue(o, s)
		return self:addk(fs, o, o)
	end

	------------------------------------------------------------------------
	-- creates and sets a number object
	-- * used in luaK:prefix() for negative (or negation of) numbers
	-- * used in (lparser) luaY:simpleexp(), luaY:fornum()
	------------------------------------------------------------------------
	function luaK:numberK(fs, r)
		local o = {} -- TValue
		self:setnvalue(o, r)
		return self:addk(fs, o, o)
	end

	------------------------------------------------------------------------
	-- creates and sets a boolean object
	-- * used only in luaK:exp2RK()
	------------------------------------------------------------------------
	function luaK:boolK(fs, b)
		local o = {} -- TValue
		self:setbvalue(o, b)
		return self:addk(fs, o, o)
	end

	------------------------------------------------------------------------
	-- creates and sets a nil object
	-- * used only in luaK:exp2RK()
	------------------------------------------------------------------------
	function luaK:nilK(fs)
		local k, v = {}, {} -- TValue
		self:setnilvalue(v)
		-- cannot use nil as key; instead use table itself to represent nil
		self:sethvalue(k, fs.h)
		return self:addk(fs, k, v)
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:setmultret(), (lparser) luaY:adjust_assign()
	------------------------------------------------------------------------
	function luaK:setreturns(fs, e, nresults)
		if e.k == "VCALL" then -- expression is an open function call?
			luaP:SETARG_C(self:getcode(fs, e), nresults + 1)
		elseif e.k == "VVARARG" then
			luaP:SETARG_B(self:getcode(fs, e), nresults + 1)
			luaP:SETARG_A(self:getcode(fs, e), fs.freereg)
			luaK:reserveregs(fs, 1)
		end
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:dischargevars(), (lparser) luaY:assignment()
	------------------------------------------------------------------------
	function luaK:setoneret(fs, e)
		if e.k == "VCALL" then -- expression is an open function call?
			e.k = "VNONRELOC"
			e.info = luaP:GETARG_A(self:getcode(fs, e))
		elseif e.k == "VVARARG" then
			luaP:SETARG_B(self:getcode(fs, e), 2)
			e.k = "VRELOCABLE" -- can relocate its simple result
		end
	end

	------------------------------------------------------------------------
	--
	-- * used in multiple locations
	------------------------------------------------------------------------
	function luaK:dischargevars(fs, e)
		local k = e.k
		if k == "VLOCAL" then
			e.k = "VNONRELOC"
		elseif k == "VUPVAL" then
			e.info = self:codeABC(fs, "OP_GETUPVAL", 0, e.info, 0)
			e.k = "VRELOCABLE"
		elseif k == "VGLOBAL" then
			e.info = self:codeABx(fs, "OP_GETGLOBAL", 0, e.info)
			e.k = "VRELOCABLE"
		elseif k == "VINDEXED" then
			self:freereg(fs, e.aux)
			self:freereg(fs, e.info)
			e.info = self:codeABC(fs, "OP_GETTABLE", 0, e.info, e.aux)
			e.k = "VRELOCABLE"
		elseif k == "VVARARG" or k == "VCALL" then
			self:setoneret(fs, e)
		else
			-- there is one value available (somewhere)
		end
	end

	------------------------------------------------------------------------
	--
	-- * used only in luaK:exp2reg()
	------------------------------------------------------------------------
	function luaK:code_label(fs, A, b, jump)
		self:getlabel(fs) -- those instructions may be jump targets
		return self:codeABC(fs, "OP_LOADBOOL", A, b, jump)
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:discharge2anyreg(), luaK:exp2reg()
	------------------------------------------------------------------------
	function luaK:discharge2reg(fs, e, reg)
		self:dischargevars(fs, e)
		local k = e.k
		if k == "VNIL" then
			self:_nil(fs, reg, 1)
		elseif k == "VFALSE" or k == "VTRUE" then
			self:codeABC(fs, "OP_LOADBOOL", reg, (e.k == "VTRUE") and 1 or 0, 0)
		elseif k == "VK" then
			self:codeABx(fs, "OP_LOADK", reg, e.info)
		elseif k == "VKNUM" then
			self:codeABx(fs, "OP_LOADK", reg, self:numberK(fs, e.nval))
		elseif k == "VRELOCABLE" then
			local pc = self:getcode(fs, e)
			luaP:SETARG_A(pc, reg)
		elseif k == "VNONRELOC" then
			if reg ~= e.info then
				self:codeABC(fs, "OP_MOVE", reg, e.info, 0)
			end
		else
			assert(e.k == "VVOID" or e.k == "VJMP")
			return -- nothing to do...
		end
		e.info = reg
		e.k = "VNONRELOC"
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:jumponcond(), luaK:codenot()
	------------------------------------------------------------------------
	function luaK:discharge2anyreg(fs, e)
		if e.k ~= "VNONRELOC" then
			self:reserveregs(fs, 1)
			self:discharge2reg(fs, e, fs.freereg - 1)
		end
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:exp2nextreg(), luaK:exp2anyreg(), luaK:storevar()
	------------------------------------------------------------------------
	function luaK:exp2reg(fs, e, reg)
		self:discharge2reg(fs, e, reg)
		if e.k == "VJMP" then
			e.t = self:concat(fs, e.t, e.info) -- put this jump in 't' list
		end
		if self:hasjumps(e) then
			local final -- position after whole expression
			local p_f = self.NO_JUMP -- position of an eventual LOAD false
			local p_t = self.NO_JUMP -- position of an eventual LOAD true
			if self:need_value(fs, e.t) or self:need_value(fs, e.f) then
				local fj = (e.k == "VJMP") and self.NO_JUMP or self:jump(fs)
				p_f = self:code_label(fs, reg, 0, 1)
				p_t = self:code_label(fs, reg, 1, 0)
				self:patchtohere(fs, fj)
			end
			final = self:getlabel(fs)
			self:patchlistaux(fs, e.f, final, reg, p_f)
			self:patchlistaux(fs, e.t, final, reg, p_t)
		end
		e.f, e.t = self.NO_JUMP, self.NO_JUMP
		e.info = reg
		e.k = "VNONRELOC"
	end

	------------------------------------------------------------------------
	--
	-- * used in multiple locations
	------------------------------------------------------------------------
	function luaK:exp2nextreg(fs, e)
		self:dischargevars(fs, e)
		self:freeexp(fs, e)
		self:reserveregs(fs, 1)
		self:exp2reg(fs, e, fs.freereg - 1)
	end

	------------------------------------------------------------------------
	--
	-- * used in multiple locations
	------------------------------------------------------------------------
	function luaK:exp2anyreg(fs, e)
		self:dischargevars(fs, e)
		if e.k == "VNONRELOC" then
			if not self:hasjumps(e) then -- exp is already in a register
				return e.info
			end
			if e.info >= fs.nactvar then -- reg. is not a local?
				self:exp2reg(fs, e, e.info) -- put value on it
				return e.info
			end
		end
		self:exp2nextreg(fs, e) -- default
		return e.info
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:exp2RK(), luaK:prefix(), luaK:posfix()
	-- * used in (lparser) luaY:yindex()
	------------------------------------------------------------------------
	function luaK:exp2val(fs, e)
		if self:hasjumps(e) then
			self:exp2anyreg(fs, e)
		else
			self:dischargevars(fs, e)
		end
	end

	------------------------------------------------------------------------
	--
	-- * used in multiple locations
	------------------------------------------------------------------------
	function luaK:exp2RK(fs, e)
		self:exp2val(fs, e)
		local k = e.k
		if k == "VKNUM" or k == "VTRUE" or k == "VFALSE" or k == "VNIL" then
			if fs.nk <= luaP.MAXINDEXRK then -- constant fit in RK operand?
				-- converted from a 2-deep ternary operator expression
				if e.k == "VNIL" then
					e.info = self:nilK(fs)
				else
					e.info = (e.k == "VKNUM") and self:numberK(fs, e.nval) or self:boolK(fs, e.k == "VTRUE")
				end
				e.k = "VK"
				return luaP:RKASK(e.info)
			end
		elseif k == "VK" then
			if e.info <= luaP.MAXINDEXRK then -- constant fit in argC?
				return luaP:RKASK(e.info)
			end
		else
			-- default
		end
		-- not a constant in the right range: put it in a register
		return self:exp2anyreg(fs, e)
	end

	------------------------------------------------------------------------
	--
	-- * used in (lparser) luaY:assignment(), luaY:localfunc(), luaY:funcstat()
	------------------------------------------------------------------------
	function luaK:storevar(fs, var, ex)
		local k = var.k
		if k == "VLOCAL" then
			self:freeexp(fs, ex)
			self:exp2reg(fs, ex, var.info)
			return
		elseif k == "VUPVAL" then
			local e = self:exp2anyreg(fs, ex)
			self:codeABC(fs, "OP_SETUPVAL", e, var.info, 0)
		elseif k == "VGLOBAL" then
			local e = self:exp2anyreg(fs, ex)
			self:codeABx(fs, "OP_SETGLOBAL", e, var.info)
		elseif k == "VINDEXED" then
			local e = self:exp2RK(fs, ex)
			self:codeABC(fs, "OP_SETTABLE", var.info, var.aux, e)
		else
			assert(0) -- invalid var kind to store
		end
		self:freeexp(fs, ex)
	end

	------------------------------------------------------------------------
	--
	-- * used only in (lparser) luaY:primaryexp()
	------------------------------------------------------------------------
	function luaK:_self(fs, e, key)
		self:exp2anyreg(fs, e)
		self:freeexp(fs, e)
		local func = fs.freereg
		self:reserveregs(fs, 2)
		self:codeABC(fs, "OP_SELF", func, e.info, self:exp2RK(fs, key))
		self:freeexp(fs, key)
		e.info = func
		e.k = "VNONRELOC"
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:goiftrue(), luaK:codenot()
	------------------------------------------------------------------------
	function luaK:invertjump(fs, e)
		local pc = self:getjumpcontrol(fs, e.info)
		assert(
			luaP:testTMode(luaP:GET_OPCODE(pc)) ~= 0
				and luaP:GET_OPCODE(pc) ~= "OP_TESTSET"
				and luaP:GET_OPCODE(pc) ~= "OP_TEST"
		)
		luaP:SETARG_A(pc, (luaP:GETARG_A(pc) == 0) and 1 or 0)
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:goiftrue(), luaK:goiffalse()
	------------------------------------------------------------------------
	function luaK:jumponcond(fs, e, cond)
		if e.k == "VRELOCABLE" then
			local ie = self:getcode(fs, e)
			if luaP:GET_OPCODE(ie) == "OP_NOT" then
				fs.pc = fs.pc - 1 -- remove previous OP_NOT
				return self:condjump(fs, "OP_TEST", luaP:GETARG_B(ie), 0, cond and 0 or 1)
			end
			-- else go through
		end
		self:discharge2anyreg(fs, e)
		self:freeexp(fs, e)
		return self:condjump(fs, "OP_TESTSET", luaP.NO_REG, e.info, cond and 1 or 0)
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:infix(), (lparser) luaY:cond()
	------------------------------------------------------------------------
	function luaK:goiftrue(fs, e)
		local pc -- pc of last jump
		self:dischargevars(fs, e)
		local k = e.k
		if k == "VK" or k == "VKNUM" or k == "VTRUE" then
			pc = self.NO_JUMP -- always true; do nothing
		elseif k == "VFALSE" then
			pc = self:jump(fs) -- always jump
		elseif k == "VJMP" then
			self:invertjump(fs, e)
			pc = e.info
		else
			pc = self:jumponcond(fs, e, false)
		end
		e.f = self:concat(fs, e.f, pc) -- insert last jump in `f' list
		self:patchtohere(fs, e.t)
		e.t = self.NO_JUMP
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:infix()
	------------------------------------------------------------------------
	function luaK:goiffalse(fs, e)
		local pc -- pc of last jump
		self:dischargevars(fs, e)
		local k = e.k
		if k == "VNIL" or k == "VFALSE" then
			pc = self.NO_JUMP -- always false; do nothing
		elseif k == "VTRUE" then
			pc = self:jump(fs) -- always jump
		elseif k == "VJMP" then
			pc = e.info
		else
			pc = self:jumponcond(fs, e, true)
		end
		e.t = self:concat(fs, e.t, pc) -- insert last jump in `t' list
		self:patchtohere(fs, e.f)
		e.f = self.NO_JUMP
	end

	------------------------------------------------------------------------
	--
	-- * used only in luaK:prefix()
	------------------------------------------------------------------------
	function luaK:codenot(fs, e)
		self:dischargevars(fs, e)
		local k = e.k
		if k == "VNIL" or k == "VFALSE" then
			e.k = "VTRUE"
		elseif k == "VK" or k == "VKNUM" or k == "VTRUE" then
			e.k = "VFALSE"
		elseif k == "VJMP" then
			self:invertjump(fs, e)
		elseif k == "VRELOCABLE" or k == "VNONRELOC" then
			self:discharge2anyreg(fs, e)
			self:freeexp(fs, e)
			e.info = self:codeABC(fs, "OP_NOT", 0, e.info, 0)
			e.k = "VRELOCABLE"
		else
			assert(0) -- cannot happen
		end
		-- interchange true and false lists
		e.f, e.t = e.t, e.f
		self:removevalues(fs, e.f)
		self:removevalues(fs, e.t)
	end

	------------------------------------------------------------------------
	--
	-- * used in (lparser) luaY:field(), luaY:primaryexp()
	------------------------------------------------------------------------
	function luaK:indexed(fs, t, k)
		t.aux = self:exp2RK(fs, k)
		t.k = "VINDEXED"
	end

	------------------------------------------------------------------------
	--
	-- * used only in luaK:codearith()
	------------------------------------------------------------------------
	function luaK:constfolding(op, e1, e2)
		local r
		if not self:isnumeral(e1) or not self:isnumeral(e2) then
			return false
		end
		local v1 = e1.nval
		local v2 = e2.nval
		if op == "OP_ADD" then
			r = self:numadd(v1, v2)
		elseif op == "OP_SUB" then
			r = self:numsub(v1, v2)
		elseif op == "OP_MUL" then
			r = self:nummul(v1, v2)
		elseif op == "OP_DIV" then
			if v2 == 0 then
				return false
			end -- do not attempt to divide by 0
			r = self:numdiv(v1, v2)
		elseif op == "OP_MOD" then
			if v2 == 0 then
				return false
			end -- do not attempt to divide by 0
			r = self:nummod(v1, v2)
		elseif op == "OP_POW" then
			r = self:numpow(v1, v2)
		elseif op == "OP_UNM" then
			r = self:numunm(v1)
		elseif op == "OP_LEN" then
			return false -- no constant folding for 'len'
		else
			assert(0)
			r = 0
		end
		if self:numisnan(r) then
			return false
		end -- do not attempt to produce NaN
		e1.nval = r
		return true
	end

	------------------------------------------------------------------------
	--
	-- * used in luaK:prefix(), luaK:posfix()
	------------------------------------------------------------------------
	function luaK:codearith(fs, op, e1, e2)
		if self:constfolding(op, e1, e2) then
			return
		else
			local o2 = (op ~= "OP_UNM" and op ~= "OP_LEN") and self:exp2RK(fs, e2) or 0
			local o1 = self:exp2RK(fs, e1)
			if o1 > o2 then
				self:freeexp(fs, e1)
				self:freeexp(fs, e2)
			else
				self:freeexp(fs, e2)
				self:freeexp(fs, e1)
			end
			e1.info = self:codeABC(fs, op, 0, o1, o2)
			e1.k = "VRELOCABLE"
		end
	end

	------------------------------------------------------------------------
	--
	-- * used only in luaK:posfix()
	------------------------------------------------------------------------
	function luaK:codecomp(fs, op, cond, e1, e2)
		local o1 = self:exp2RK(fs, e1)
		local o2 = self:exp2RK(fs, e2)
		self:freeexp(fs, e2)
		self:freeexp(fs, e1)
		if cond == 0 and op ~= "OP_EQ" then
			-- exchange args to replace by `<' or `<='
			o1, o2 = o2, o1 -- o1 <==> o2
			cond = 1
		end
		e1.info = self:condjump(fs, op, cond, o1, o2)
		e1.k = "VJMP"
	end

	------------------------------------------------------------------------
	--
	-- * used only in (lparser) luaY:subexpr()
	------------------------------------------------------------------------
	function luaK:prefix(fs, op, e)
		local e2 = {} -- expdesc
		e2.t, e2.f = self.NO_JUMP, self.NO_JUMP
		e2.k = "VKNUM"
		e2.nval = 0
		if op == "OPR_MINUS" then
			if not self:isnumeral(e) then
				self:exp2anyreg(fs, e) -- cannot operate on non-numeric constants
			end
			self:codearith(fs, "OP_UNM", e, e2)
		elseif op == "OPR_NOT" then
			self:codenot(fs, e)
		elseif op == "OPR_LEN" then
			self:exp2anyreg(fs, e) -- cannot operate on constants
			self:codearith(fs, "OP_LEN", e, e2)
		else
			assert(0)
		end
	end

	------------------------------------------------------------------------
	--
	-- * used only in (lparser) luaY:subexpr()
	------------------------------------------------------------------------
	function luaK:infix(fs, op, v)
		if op == "OPR_AND" then
			self:goiftrue(fs, v)
		elseif op == "OPR_OR" then
			self:goiffalse(fs, v)
		elseif op == "OPR_CONCAT" then
			self:exp2nextreg(fs, v) -- operand must be on the 'stack'
		elseif
			op == "OPR_ADD"
			or op == "OPR_SUB"
			or op == "OPR_MUL"
			or op == "OPR_DIV"
			or op == "OPR_MOD"
			or op == "OPR_POW"
		then
			if not self:isnumeral(v) then
				self:exp2RK(fs, v)
			end
		else
			self:exp2RK(fs, v)
		end
	end

	------------------------------------------------------------------------
	--
	-- * used only in (lparser) luaY:subexpr()
	------------------------------------------------------------------------
	-- table lookups to simplify testing
	luaK.arith_op = {
		OPR_ADD = "OP_ADD",
		OPR_SUB = "OP_SUB",
		OPR_MUL = "OP_MUL",
		OPR_DIV = "OP_DIV",
		OPR_MOD = "OP_MOD",
		OPR_POW = "OP_POW",
	}
	luaK.comp_op = {
		OPR_EQ = "OP_EQ",
		OPR_NE = "OP_EQ",
		OPR_LT = "OP_LT",
		OPR_LE = "OP_LE",
		OPR_GT = "OP_LT",
		OPR_GE = "OP_LE",
	}
	luaK.comp_cond = {
		OPR_EQ = 1,
		OPR_NE = 0,
		OPR_LT = 1,
		OPR_LE = 1,
		OPR_GT = 0,
		OPR_GE = 0,
	}
	function luaK:posfix(fs, op, e1, e2)
		-- needed because e1 = e2 doesn't copy values...
		-- * in 5.0.x, only k/info/aux/t/f copied, t for AND, f for OR
		--   but here, all elements are copied for completeness' sake
		local function copyexp(e1, e2)
			e1.k = e2.k
			e1.info = e2.info
			e1.aux = e2.aux
			e1.nval = e2.nval
			e1.t = e2.t
			e1.f = e2.f
		end
		if op == "OPR_AND" then
			assert(e1.t == self.NO_JUMP) -- list must be closed
			self:dischargevars(fs, e2)
			e2.f = self:concat(fs, e2.f, e1.f)
			copyexp(e1, e2)
		elseif op == "OPR_OR" then
			assert(e1.f == self.NO_JUMP) -- list must be closed
			self:dischargevars(fs, e2)
			e2.t = self:concat(fs, e2.t, e1.t)
			copyexp(e1, e2)
		elseif op == "OPR_CONCAT" then
			self:exp2val(fs, e2)
			if e2.k == "VRELOCABLE" and luaP:GET_OPCODE(self:getcode(fs, e2)) == "OP_CONCAT" then
				assert(e1.info == luaP:GETARG_B(self:getcode(fs, e2)) - 1)
				self:freeexp(fs, e1)
				luaP:SETARG_B(self:getcode(fs, e2), e1.info)
				e1.k = "VRELOCABLE"
				e1.info = e2.info
			else
				self:exp2nextreg(fs, e2) -- operand must be on the 'stack'
				self:codearith(fs, "OP_CONCAT", e1, e2)
			end
		else
			-- the following uses a table lookup in place of conditionals
			local arith = self.arith_op[op]
			if arith then
				self:codearith(fs, arith, e1, e2)
			else
				local comp = self.comp_op[op]
				if comp then
					self:codecomp(fs, comp, self.comp_cond[op], e1, e2)
				else
					assert(0)
				end
			end --if arith
		end --if op
	end

	------------------------------------------------------------------------
	-- adjusts debug information for last instruction written, in order to
	-- change the line where item comes into existence
	-- * used in (lparser) luaY:funcargs(), luaY:forbody(), luaY:funcstat()
	------------------------------------------------------------------------
	function luaK:fixline(fs, line)
		fs.f.lineinfo[fs.pc - 1] = line
	end

	------------------------------------------------------------------------
	-- general function to write an instruction into the instruction buffer,
	-- sets debug information too
	-- * used in luaK:codeABC(), luaK:codeABx()
	-- * called directly by (lparser) luaY:whilestat()
	------------------------------------------------------------------------
	function luaK:code(fs, i, line)
		local f = fs.f
		self:dischargejpc(fs) -- 'pc' will change
		-- put new instruction in code array
		luaY:growvector(fs.L, f.code, fs.pc, f.sizecode, nil, luaY.MAX_INT, "code size overflow")
		f.code[fs.pc] = i
		-- save corresponding line information
		luaY:growvector(fs.L, f.lineinfo, fs.pc, f.sizelineinfo, nil, luaY.MAX_INT, "code size overflow")
		f.lineinfo[fs.pc] = line
		local pc = fs.pc
		fs.pc = fs.pc + 1
		return pc
	end

	------------------------------------------------------------------------
	-- writes an instruction of type ABC
	-- * calls luaK:code()
	------------------------------------------------------------------------
	function luaK:codeABC(fs, o, a, b, c)
		assert(luaP:getOpMode(o) == luaP.OpMode.iABC)
		assert(luaP:getBMode(o) ~= luaP.OpArgMask.OpArgN or b == 0)
		assert(luaP:getCMode(o) ~= luaP.OpArgMask.OpArgN or c == 0)
		return self:code(fs, luaP:CREATE_ABC(o, a, b, c), fs.ls.lastline)
	end

	------------------------------------------------------------------------
	-- writes an instruction of type ABx
	-- * calls luaK:code(), called by luaK:codeAsBx()
	------------------------------------------------------------------------
	function luaK:codeABx(fs, o, a, bc)
		assert(luaP:getOpMode(o) == luaP.OpMode.iABx or luaP:getOpMode(o) == luaP.OpMode.iAsBx)
		assert(luaP:getCMode(o) == luaP.OpArgMask.OpArgN)
		return self:code(fs, luaP:CREATE_ABx(o, a, bc), fs.ls.lastline)
	end

	------------------------------------------------------------------------
	--
	-- * used in (lparser) luaY:closelistfield(), luaY:lastlistfield()
	------------------------------------------------------------------------
	function luaK:setlist(fs, base, nelems, tostore)
		local c = math.floor((nelems - 1) / luaP.LFIELDS_PER_FLUSH) + 1
		local b = (tostore == luaY.LUA_MULTRET) and 0 or tostore
		assert(tostore ~= 0)
		if c <= luaP.MAXARG_C then
			self:codeABC(fs, "OP_SETLIST", base, b, c)
		else
			self:codeABC(fs, "OP_SETLIST", base, b, 0)
			self:code(fs, luaP:CREATE_Inst(c), fs.ls.lastline)
		end
		fs.freereg = base + 1 -- free registers with list values
	end

	return function(a)
		luaY = a
		return luaK
	end
end

-- ======================================================================
-- Lua VM module: VM/LuaP
-- ======================================================================
defs["VM/LuaP"] = function(script, require)
	--# selene: allow(incorrect_standard_library_use, multiple_statements, shadowing, unused_variable, empty_if, divide_by_zero, unbalanced_assignments)
	--[[--------------------------------------------------------------------

  lopcodes.lua
  Lua 5 virtual machine opcodes in Lua
  This file is part of Yueliang.

  Copyright (c) 2006 Kein-Hong Man <khman@users.sf.net>
  The COPYRIGHT file describes the conditions
  under which this software may be distributed.

  See the ChangeLog for more information.

----------------------------------------------------------------------]]

	--[[--------------------------------------------------------------------
-- Notes:
-- * an Instruction is a table with OP, A, B, C, Bx elements; this
--   makes the code easy to follow and should allow instruction handling
--   to work with doubles and ints
-- * WARNING luaP:Instruction outputs instructions encoded in little-
--   endian form and field size and positions are hard-coded
--
-- Not implemented:
-- *
--
-- Added:
-- * luaP:CREATE_Inst(c): create an inst from a number (for OP_SETLIST)
-- * luaP:Instruction(i): convert field elements to a 4-char string
-- * luaP:DecodeInst(x): convert 4-char string into field elements
--
-- Changed in 5.1.x:
-- * POS_OP added, instruction field positions changed
-- * some symbol names may have changed, e.g. LUAI_BITSINT
-- * new operators for RK indices: BITRK, ISK(x), INDEXK(r), RKASK(x)
-- * OP_MOD, OP_LEN is new
-- * OP_TEST is now OP_TESTSET, OP_TEST is new
-- * OP_FORLOOP, OP_TFORLOOP adjusted, OP_FORPREP is new
-- * OP_TFORPREP deleted
-- * OP_SETLIST and OP_SETLISTO merged and extended
-- * OP_VARARG is new
-- * many changes to implementation of OpMode data
----------------------------------------------------------------------]]

	local luaP = {}

	--[[
===========================================================================
  We assume that instructions are unsigned numbers.
  All instructions have an opcode in the first 6 bits.
  Instructions can have the following fields:
        'A' : 8 bits
        'B' : 9 bits
        'C' : 9 bits
        'Bx' : 18 bits ('B' and 'C' together)
        'sBx' : signed Bx

  A signed argument is represented in excess K; that is, the number
  value is the unsigned value minus K. K is exactly the maximum value
  for that argument (so that -max is represented by 0, and +max is
  represented by 2*max), which is half the maximum for the corresponding
  unsigned argument.
===========================================================================
--]]

	luaP.OpMode = { iABC = 0, iABx = 1, iAsBx = 2 } -- basic instruction format

	------------------------------------------------------------------------
	-- size and position of opcode arguments.
	-- * WARNING size and position is hard-coded elsewhere in this script
	------------------------------------------------------------------------
	luaP.SIZE_C = 9
	luaP.SIZE_B = 9
	luaP.SIZE_Bx = luaP.SIZE_C + luaP.SIZE_B
	luaP.SIZE_A = 8

	luaP.SIZE_OP = 6

	luaP.POS_OP = 0
	luaP.POS_A = luaP.POS_OP + luaP.SIZE_OP
	luaP.POS_C = luaP.POS_A + luaP.SIZE_A
	luaP.POS_B = luaP.POS_C + luaP.SIZE_C
	luaP.POS_Bx = luaP.POS_C

	------------------------------------------------------------------------
	-- limits for opcode arguments.
	-- we use (signed) int to manipulate most arguments,
	-- so they must fit in LUAI_BITSINT-1 bits (-1 for sign)
	------------------------------------------------------------------------
	-- removed "#if SIZE_Bx < BITS_INT-1" test, assume this script is
	-- running on a Lua VM with double or int as LUA_NUMBER

	luaP.MAXARG_Bx = math.ldexp(1, luaP.SIZE_Bx) - 1
	luaP.MAXARG_sBx = math.floor(luaP.MAXARG_Bx / 2) -- 'sBx' is signed

	luaP.MAXARG_A = math.ldexp(1, luaP.SIZE_A) - 1
	luaP.MAXARG_B = math.ldexp(1, luaP.SIZE_B) - 1
	luaP.MAXARG_C = math.ldexp(1, luaP.SIZE_C) - 1

	-- creates a mask with 'n' 1 bits at position 'p'
	-- MASK1(n,p) deleted, not required
	-- creates a mask with 'n' 0 bits at position 'p'
	-- MASK0(n,p) deleted, not required

	--[[--------------------------------------------------------------------
  Visual representation for reference:

   31    |    |     |            0      bit position
    +-----+-----+-----+----------+
    |  B  |  C  |  A  |  Opcode  |      iABC format
    +-----+-----+-----+----------+
    -  9  -  9  -  8  -    6     -      field sizes
    +-----+-----+-----+----------+
    |   [s]Bx   |  A  |  Opcode  |      iABx | iAsBx format
    +-----+-----+-----+----------+

----------------------------------------------------------------------]]

	------------------------------------------------------------------------
	-- the following macros help to manipulate instructions
	-- * changed to a table object representation, very clean compared to
	--   the [nightmare] alternatives of using a number or a string
	-- * Bx is a separate element from B and C, since there is never a need
	--   to split Bx in the parser or code generator
	------------------------------------------------------------------------

	-- these accept or return opcodes in the form of string names
	function luaP:GET_OPCODE(i)
		return self.ROpCode[i.OP]
	end
	function luaP:SET_OPCODE(i, o)
		i.OP = self.OpCode[o]
	end

	function luaP:GETARG_A(i)
		return i.A
	end
	function luaP:SETARG_A(i, u)
		i.A = u
	end

	function luaP:GETARG_B(i)
		return i.B
	end
	function luaP:SETARG_B(i, b)
		i.B = b
	end

	function luaP:GETARG_C(i)
		return i.C
	end
	function luaP:SETARG_C(i, b)
		i.C = b
	end

	function luaP:GETARG_Bx(i)
		return i.Bx
	end
	function luaP:SETARG_Bx(i, b)
		i.Bx = b
	end

	function luaP:GETARG_sBx(i)
		return i.Bx - self.MAXARG_sBx
	end
	function luaP:SETARG_sBx(i, b)
		i.Bx = b + self.MAXARG_sBx
	end

	function luaP:CREATE_ABC(o, a, b, c)
		return { OP = self.OpCode[o], A = a, B = b, C = c }
	end

	function luaP:CREATE_ABx(o, a, bc)
		return { OP = self.OpCode[o], A = a, Bx = bc }
	end

	------------------------------------------------------------------------
	-- create an instruction from a number (for OP_SETLIST)
	------------------------------------------------------------------------
	function luaP:CREATE_Inst(c)
		local o = c % 64
		c = (c - o) / 64
		local a = c % 256
		c = (c - a) / 256
		return self:CREATE_ABx(o, a, c)
	end

	------------------------------------------------------------------------
	-- returns a 4-char string little-endian encoded form of an instruction
	------------------------------------------------------------------------
	function luaP:Instruction(i)
		if i.Bx then
			-- change to OP/A/B/C format
			i.C = i.Bx % 512
			i.B = (i.Bx - i.C) / 512
		end
		local I = i.A * 64 + i.OP
		local c0 = I % 256
		I = i.C * 64 + (I - c0) / 256 -- 6 bits of A left
		local c1 = I % 256
		I = i.B * 128 + (I - c1) / 256 -- 7 bits of C left
		local c2 = I % 256
		local c3 = (I - c2) / 256
		return string.char(c0, c1, c2, c3)
	end

	------------------------------------------------------------------------
	-- decodes a 4-char little-endian string into an instruction struct
	------------------------------------------------------------------------
	function luaP:DecodeInst(x)
		local byte = string.byte
		local i = {}
		local I = byte(x, 1)
		local op = I % 64
		i.OP = op
		I = byte(x, 2) * 4 + (I - op) / 64 -- 2 bits of c0 left
		local a = I % 256
		i.A = a
		I = byte(x, 3) * 4 + (I - a) / 256 -- 2 bits of c1 left
		local c = I % 512
		i.C = c
		i.B = byte(x, 4) * 2 + (I - c) / 512 -- 1 bits of c2 left
		local opmode = self.OpMode[tonumber(string.sub(self.opmodes[op + 1], 7, 7))]
		if opmode ~= "iABC" then
			i.Bx = i.B * 512 + i.C
		end
		return i
	end

	------------------------------------------------------------------------
	-- Macros to operate RK indices
	-- * these use arithmetic instead of bit ops
	------------------------------------------------------------------------

	-- this bit 1 means constant (0 means register)
	luaP.BITRK = math.ldexp(1, luaP.SIZE_B - 1)

	-- test whether value is a constant
	function luaP:ISK(x)
		return x >= self.BITRK
	end

	-- gets the index of the constant
	function luaP:INDEXK(x)
		return x - self.BITRK
	end

	luaP.MAXINDEXRK = luaP.BITRK - 1

	-- code a constant index as a RK value
	function luaP:RKASK(x)
		return x + self.BITRK
	end

	------------------------------------------------------------------------
	-- invalid register that fits in 8 bits
	------------------------------------------------------------------------
	luaP.NO_REG = luaP.MAXARG_A

	------------------------------------------------------------------------
	-- R(x) - register
	-- Kst(x) - constant (in constant table)
	-- RK(x) == if ISK(x) then Kst(INDEXK(x)) else R(x)
	------------------------------------------------------------------------

	------------------------------------------------------------------------
	-- grep "ORDER OP" if you change these enums
	------------------------------------------------------------------------

	--[[--------------------------------------------------------------------
Lua virtual machine opcodes (enum OpCode):
------------------------------------------------------------------------
name          args    description
------------------------------------------------------------------------
OP_MOVE       A B     R(A) := R(B)
OP_LOADK      A Bx    R(A) := Kst(Bx)
OP_LOADBOOL   A B C   R(A) := (Bool)B; if (C) pc++
OP_LOADNIL    A B     R(A) := ... := R(B) := nil
OP_GETUPVAL   A B     R(A) := UpValue[B]
OP_GETGLOBAL  A Bx    R(A) := Gbl[Kst(Bx)]
OP_GETTABLE   A B C   R(A) := R(B)[RK(C)]
OP_SETGLOBAL  A Bx    Gbl[Kst(Bx)] := R(A)
OP_SETUPVAL   A B     UpValue[B] := R(A)
OP_SETTABLE   A B C   R(A)[RK(B)] := RK(C)
OP_NEWTABLE   A B C   R(A) := {} (size = B,C)
OP_SELF       A B C   R(A+1) := R(B); R(A) := R(B)[RK(C)]
OP_ADD        A B C   R(A) := RK(B) + RK(C)
OP_SUB        A B C   R(A) := RK(B) - RK(C)
OP_MUL        A B C   R(A) := RK(B) * RK(C)
OP_DIV        A B C   R(A) := RK(B) / RK(C)
OP_MOD        A B C   R(A) := RK(B) % RK(C)
OP_POW        A B C   R(A) := RK(B) ^ RK(C)
OP_UNM        A B     R(A) := -R(B)
OP_NOT        A B     R(A) := not R(B)
OP_LEN        A B     R(A) := length of R(B)
OP_CONCAT     A B C   R(A) := R(B).. ... ..R(C)
OP_JMP        sBx     pc+=sBx
OP_EQ         A B C   if ((RK(B) == RK(C)) ~= A) then pc++
OP_LT         A B C   if ((RK(B) <  RK(C)) ~= A) then pc++
OP_LE         A B C   if ((RK(B) <= RK(C)) ~= A) then pc++
OP_TEST       A C     if not (R(A) <=> C) then pc++
OP_TESTSET    A B C   if (R(B) <=> C) then R(A) := R(B) else pc++
OP_CALL       A B C   R(A), ... ,R(A+C-2) := R(A)(R(A+1), ... ,R(A+B-1))
OP_TAILCALL   A B C   return R(A)(R(A+1), ... ,R(A+B-1))
OP_RETURN     A B     return R(A), ... ,R(A+B-2)  (see note)
OP_FORLOOP    A sBx   R(A)+=R(A+2);
                      if R(A) <?= R(A+1) then { pc+=sBx; R(A+3)=R(A) }
OP_FORPREP    A sBx   R(A)-=R(A+2); pc+=sBx
OP_TFORLOOP   A C     R(A+3), ... ,R(A+2+C) := R(A)(R(A+1), R(A+2));
                      if R(A+3) ~= nil then R(A+2)=R(A+3) else pc++
OP_SETLIST    A B C   R(A)[(C-1)*FPF+i] := R(A+i), 1 <= i <= B
OP_CLOSE      A       close all variables in the stack up to (>=) R(A)
OP_CLOSURE    A Bx    R(A) := closure(KPROTO[Bx], R(A), ... ,R(A+n))
OP_VARARG     A B     R(A), R(A+1), ..., R(A+B-1) = vararg
----------------------------------------------------------------------]]

	luaP.opnames = {} -- opcode names
	luaP.OpCode = {} -- lookup name -> number
	luaP.ROpCode = {} -- lookup number -> name

	------------------------------------------------------------------------
	-- ORDER OP
	------------------------------------------------------------------------
	local i = 0
	for v in
		string.gmatch(
			[[
MOVE LOADK LOADBOOL LOADNIL GETUPVAL
GETGLOBAL GETTABLE SETGLOBAL SETUPVAL SETTABLE
NEWTABLE SELF ADD SUB MUL
DIV MOD POW UNM NOT
LEN CONCAT JMP EQ LT
LE TEST TESTSET CALL TAILCALL
RETURN FORLOOP FORPREP TFORLOOP SETLIST
CLOSE CLOSURE VARARG
]],
			"%S+"
		)
	do
		local n = "OP_" .. v
		luaP.opnames[i] = v
		luaP.OpCode[n] = i
		luaP.ROpCode[i] = n
		i = i + 1
	end
	luaP.NUM_OPCODES = i

	--[[
===========================================================================
  Notes:
  (*) In OP_CALL, if (B == 0) then B = top. C is the number of returns - 1,
      and can be 0: OP_CALL then sets 'top' to last_result+1, so
      next open instruction (OP_CALL, OP_RETURN, OP_SETLIST) may use 'top'.
  (*) In OP_VARARG, if (B == 0) then use actual number of varargs and
      set top (like in OP_CALL with C == 0).
  (*) In OP_RETURN, if (B == 0) then return up to 'top'
  (*) In OP_SETLIST, if (B == 0) then B = 'top';
      if (C == 0) then next 'instruction' is real C
  (*) For comparisons, A specifies what condition the test should accept
      (true or false).
  (*) All 'skips' (pc++) assume that next instruction is a jump
===========================================================================
--]]

	--[[--------------------------------------------------------------------
  masks for instruction properties. The format is:
  bits 0-1: op mode
  bits 2-3: C arg mode
  bits 4-5: B arg mode
  bit 6: instruction set register A
  bit 7: operator is a test

  for OpArgMask:
  OpArgN - argument is not used
  OpArgU - argument is used
  OpArgR - argument is a register or a jump offset
  OpArgK - argument is a constant or register/constant
----------------------------------------------------------------------]]

	-- was enum OpArgMask
	luaP.OpArgMask = { OpArgN = 0, OpArgU = 1, OpArgR = 2, OpArgK = 3 }

	------------------------------------------------------------------------
	-- e.g. to compare with symbols, luaP:getOpMode(...) == luaP.OpCode.iABC
	-- * accepts opcode parameter as strings, e.g. "OP_MOVE"
	------------------------------------------------------------------------

	function luaP:getOpMode(m)
		return self.opmodes[self.OpCode[m]] % 4
	end

	function luaP:getBMode(m)
		return math.floor(self.opmodes[self.OpCode[m]] / 16) % 4
	end

	function luaP:getCMode(m)
		return math.floor(self.opmodes[self.OpCode[m]] / 4) % 4
	end

	function luaP:testAMode(m)
		return math.floor(self.opmodes[self.OpCode[m]] / 64) % 2
	end

	function luaP:testTMode(m)
		return math.floor(self.opmodes[self.OpCode[m]] / 128)
	end

	-- luaP_opnames[] is set above, as the luaP.opnames table

	-- number of list items to accumulate before a SETLIST instruction
	luaP.LFIELDS_PER_FLUSH = 50

	------------------------------------------------------------------------
	-- build instruction properties array
	-- * deliberately coded to look like the C equivalent
	------------------------------------------------------------------------
	local function opmode(t, a, b, c, m)
		local luaP = luaP
		return t * 128 + a * 64 + luaP.OpArgMask[b] * 16 + luaP.OpArgMask[c] * 4 + luaP.OpMode[m]
	end

	-- ORDER OP
	luaP.opmodes = {
		-- T A B C mode opcode
		opmode(0, 1, "OpArgK", "OpArgN", "iABx"), -- OP_LOADK
		opmode(0, 1, "OpArgU", "OpArgU", "iABC"), -- OP_LOADBOOL
		opmode(0, 1, "OpArgR", "OpArgN", "iABC"), -- OP_LOADNIL
		opmode(0, 1, "OpArgU", "OpArgN", "iABC"), -- OP_GETUPVAL
		opmode(0, 1, "OpArgK", "OpArgN", "iABx"), -- OP_GETGLOBAL
		opmode(0, 1, "OpArgR", "OpArgK", "iABC"), -- OP_GETTABLE
		opmode(0, 0, "OpArgK", "OpArgN", "iABx"), -- OP_SETGLOBAL
		opmode(0, 0, "OpArgU", "OpArgN", "iABC"), -- OP_SETUPVAL
		opmode(0, 0, "OpArgK", "OpArgK", "iABC"), -- OP_SETTABLE
		opmode(0, 1, "OpArgU", "OpArgU", "iABC"), -- OP_NEWTABLE
		opmode(0, 1, "OpArgR", "OpArgK", "iABC"), -- OP_SELF
		opmode(0, 1, "OpArgK", "OpArgK", "iABC"), -- OP_ADD
		opmode(0, 1, "OpArgK", "OpArgK", "iABC"), -- OP_SUB
		opmode(0, 1, "OpArgK", "OpArgK", "iABC"), -- OP_MUL
		opmode(0, 1, "OpArgK", "OpArgK", "iABC"), -- OP_DIV
		opmode(0, 1, "OpArgK", "OpArgK", "iABC"), -- OP_MOD
		opmode(0, 1, "OpArgK", "OpArgK", "iABC"), -- OP_POW
		opmode(0, 1, "OpArgR", "OpArgN", "iABC"), -- OP_UNM
		opmode(0, 1, "OpArgR", "OpArgN", "iABC"), -- OP_NOT
		opmode(0, 1, "OpArgR", "OpArgN", "iABC"), -- OP_LEN
		opmode(0, 1, "OpArgR", "OpArgR", "iABC"), -- OP_CONCAT
		opmode(0, 0, "OpArgR", "OpArgN", "iAsBx"), -- OP_JMP
		opmode(1, 0, "OpArgK", "OpArgK", "iABC"), -- OP_EQ
		opmode(1, 0, "OpArgK", "OpArgK", "iABC"), -- OP_LT
		opmode(1, 0, "OpArgK", "OpArgK", "iABC"), -- OP_LE
		opmode(1, 1, "OpArgR", "OpArgU", "iABC"), -- OP_TEST
		opmode(1, 1, "OpArgR", "OpArgU", "iABC"), -- OP_TESTSET
		opmode(0, 1, "OpArgU", "OpArgU", "iABC"), -- OP_CALL
		opmode(0, 1, "OpArgU", "OpArgU", "iABC"), -- OP_TAILCALL
		opmode(0, 0, "OpArgU", "OpArgN", "iABC"), -- OP_RETURN
		opmode(0, 1, "OpArgR", "OpArgN", "iAsBx"), -- OP_FORLOOP
		opmode(0, 1, "OpArgR", "OpArgN", "iAsBx"), -- OP_FORPREP
		opmode(1, 0, "OpArgN", "OpArgU", "iABC"), -- OP_TFORLOOP
		opmode(0, 0, "OpArgU", "OpArgU", "iABC"), -- OP_SETLIST
		opmode(0, 0, "OpArgN", "OpArgN", "iABC"), -- OP_CLOSE
		opmode(0, 1, "OpArgU", "OpArgN", "iABx"), -- OP_CLOSURE
		opmode(0, 1, "OpArgU", "OpArgN", "iABC"), -- OP_VARARG
	}
	-- an awkward way to set a zero-indexed table...
	luaP.opmodes[0] = opmode(0, 1, "OpArgR", "OpArgN", "iABC") -- OP_MOVE

	return luaP
end

-- ======================================================================
-- Lua VM module: VM/LuaU
-- ======================================================================
defs["VM/LuaU"] = function(script, require)
	--# selene: allow(incorrect_standard_library_use, multiple_statements, shadowing, unused_variable, empty_if, divide_by_zero, unbalanced_assignments)
	--[[--------------------------------------------------------------------

  ldump.lua
  Save precompiled Lua chunks
  This file is part of Yueliang.

  Copyright (c) 2006 Kein-Hong Man <khman@users.sf.net>
  The COPYRIGHT file describes the conditions
  under which this software may be distributed.

  See the ChangeLog for more information.

----------------------------------------------------------------------]]

	--[[--------------------------------------------------------------------
-- Notes:
-- * WARNING! byte order (little endian) and data type sizes for header
--   signature values hard-coded; see luaU:header
-- * chunk writer generators are included, see below
-- * one significant difference is that instructions are still in table
--   form (with OP/A/B/C/Bx fields) and luaP:Instruction() is needed to
--   convert them into 4-char strings
--
-- Not implemented:
-- * DumpVar, DumpMem has been removed
-- * DumpVector folded into folded into DumpDebug, DumpCode
--
-- Added:
-- * for convenience, the following two functions have been added:
--   luaU:make_setS: create a chunk writer that writes to a string
--   luaU:make_setF: create a chunk writer that writes to a file
--   (lua.h contains a typedef for lua_Writer/lua_Chunkwriter, and
--    a Lua-based implementation exists, writer() in lstrlib.c)
-- * luaU:ttype(o) (from lobject.h)
-- * for converting number types to its binary equivalent:
--   luaU:from_double(x): encode double value for writing
--   luaU:from_int(x): encode integer value for writing
--     (error checking is limited for these conversion functions)
--     (double conversion does not support denormals or NaNs)
--
-- Changed in 5.1.x:
-- * the dumper was mostly rewritten in Lua 5.1.x, so notes on the
--   differences between 5.0.x and 5.1.x is limited
-- * LUAC_VERSION bumped to 0x51, LUAC_FORMAT added
-- * developer is expected to adjust LUAC_FORMAT in order to identify
--   non-standard binary chunk formats
-- * header signature code is smaller, has been simplified, and is
--   tested as a single unit; its logic is shared with the undumper
-- * no more endian conversion, invalid endianness mean rejection
-- * opcode field sizes are no longer exposed in the header
-- * code moved to front of a prototype, followed by constants
-- * debug information moved to the end of the binary chunk, and the
--   relevant functions folded into a single function
-- * luaU:dump returns a writer status code
-- * chunk writer now implements status code because dumper uses it
-- * luaU:endianness removed
----------------------------------------------------------------------]]

	--requires luaP
	local luaU = {}
	local luaP = require(script and script.Parent.LuaP or "LuaP")

	-- mark for precompiled code ('<esc>Lua') (from lua.h)
	luaU.LUA_SIGNATURE = "\27Lua"

	-- constants used by dumper (from lua.h)
	luaU.LUA_TNUMBER = 3
	luaU.LUA_TSTRING = 4
	luaU.LUA_TNIL = 0
	luaU.LUA_TBOOLEAN = 1
	luaU.LUA_TNONE = -1

	-- constants for header of binary files (from lundump.h)
	luaU.LUAC_VERSION = 0x51 -- this is Lua 5.1
	luaU.LUAC_FORMAT = 0 -- this is the official format
	luaU.LUAC_HEADERSIZE = 12 -- size of header of binary files

	--[[--------------------------------------------------------------------
-- Additional functions to handle chunk writing
-- * to use make_setS and make_setF, see test_ldump.lua elsewhere
----------------------------------------------------------------------]]

	------------------------------------------------------------------------
	-- create a chunk writer that writes to a string
	-- * returns the writer function and a table containing the string
	-- * to get the final result, look in buff.data
	------------------------------------------------------------------------
	function luaU:make_setS()
		local buff = {}
		buff.data = ""
		local writer = function(s, buff) -- chunk writer
			if not s then
				return 0
			end
			buff.data = buff.data .. s
			return 0
		end
		return writer, buff
	end

	------------------------------------------------------------------------
	-- create a chunk writer that writes to a file
	-- * returns the writer function and a table containing the file handle
	-- * if a nil is passed, then writer should close the open file
	------------------------------------------------------------------------

	function luaU:make_setF(filename)
		local buff = {}
		buff.h = type(filename) == "string" and io.open(filename, "wb") or filename
		if not buff.h then
			return nil
		end
		local writer = function(s, buff) -- chunk writer
			if not buff.h then
				return 0
			end
			if not s then
				if buff.h:close() then
					return 0
				end
			else
				if buff.h:write(s) then
					return 0
				end
			end
			return 1
		end
		return writer, buff
	end

	------------------------------------------------------------------------
	-- works like the lobject.h version except that TObject used in these
	-- scripts only has a 'value' field, no 'tt' field (native types used)
	------------------------------------------------------------------------
	function luaU:ttype(o)
		local tt = type(o.value)
		if tt == "number" then
			return self.LUA_TNUMBER
		elseif tt == "string" then
			return self.LUA_TSTRING
		elseif tt == "nil" then
			return self.LUA_TNIL
		elseif tt == "boolean" then
			return self.LUA_TBOOLEAN
		else
			return self.LUA_TNONE -- the rest should not appear
		end
	end

	-----------------------------------------------------------------------
	-- converts a IEEE754 double number to an 8-byte little-endian string
	-- * luaU:from_double() and luaU:from_int() are adapted from ChunkBake
	-- * supports +/- Infinity, but not denormals or NaNs
	-----------------------------------------------------------------------
	function luaU:from_double(x)
		local function grab_byte(v)
			local c = v % 256
			return (v - c) / 256, string.char(c)
		end
		local sign = 0
		if x < 0 then
			sign = 1
			x = -x
		end
		local mantissa, exponent = math.frexp(x)
		if x == 0 then -- zero
			mantissa, exponent = 0, 0
		elseif x == 1 / 0 then
			mantissa, exponent = 0, 2047
		else
			mantissa = (mantissa * 2 - 1) * math.ldexp(0.5, 53)
			exponent = exponent + 1022
		end
		local v, byte = "" -- convert to bytes
		x = math.floor(mantissa)
		for i = 1, 6 do
			x, byte = grab_byte(x)
			v = v .. byte -- 47:0
		end
		x, byte = grab_byte(exponent * 16 + x)
		v = v .. byte -- 55:48
		x, byte = grab_byte(sign * 128 + x)
		v = v .. byte -- 63:56
		return v
	end

	-----------------------------------------------------------------------
	-- converts a number to a little-endian 32-bit integer string
	-- * input value assumed to not overflow, can be signed/unsigned
	-----------------------------------------------------------------------
	function luaU:from_int(x)
		local v = ""
		x = math.floor(x)
		if x < 0 then
			x = 4294967296 + x
		end -- ULONG_MAX+1
		for i = 1, 4 do
			local c = x % 256
			v = v .. string.char(c)
			x = math.floor(x / 256)
		end
		return v
	end

	--[[--------------------------------------------------------------------
-- Functions to make a binary chunk
-- * many functions have the size parameter removed, since output is
--   in the form of a string and some sizes are implicit or hard-coded
----------------------------------------------------------------------]]

	--[[--------------------------------------------------------------------
-- struct DumpState:
--   L  -- lua_State (not used in this script)
--   writer  -- lua_Writer (chunk writer function)
--   data  -- void* (chunk writer context or data already written)
--   strip  -- if true, don't write any debug information
--   status  -- if non-zero, an error has occured
----------------------------------------------------------------------]]

	------------------------------------------------------------------------
	-- dumps a block of bytes
	-- * lua_unlock(D.L), lua_lock(D.L) unused
	------------------------------------------------------------------------
	function luaU:DumpBlock(b, D)
		if D.status == 0 then
			-- lua_unlock(D->L);
			D.status = D.write(b, D.data)
			-- lua_lock(D->L);
		end
	end

	------------------------------------------------------------------------
	-- dumps a char
	------------------------------------------------------------------------
	function luaU:DumpChar(y, D)
		self:DumpBlock(string.char(y), D)
	end

	------------------------------------------------------------------------
	-- dumps a 32-bit signed or unsigned integer (for int) (hard-coded)
	------------------------------------------------------------------------
	function luaU:DumpInt(x, D)
		self:DumpBlock(self:from_int(x), D)
	end

	------------------------------------------------------------------------
	-- dumps a lua_Number (hard-coded as a double)
	------------------------------------------------------------------------
	function luaU:DumpNumber(x, D)
		self:DumpBlock(self:from_double(x), D)
	end

	------------------------------------------------------------------------
	-- dumps a Lua string (size type is hard-coded)
	------------------------------------------------------------------------
	function luaU:DumpString(s, D)
		if s == nil then
			self:DumpInt(0, D)
		else
			s = s .. "\0" -- include trailing '\0'
			self:DumpInt(#s, D)
			self:DumpBlock(s, D)
		end
	end

	------------------------------------------------------------------------
	-- dumps instruction block from function prototype
	------------------------------------------------------------------------
	function luaU:DumpCode(f, D)
		local n = f.sizecode
		--was DumpVector
		self:DumpInt(n, D)
		for i = 0, n - 1 do
			self:DumpBlock(luaP:Instruction(f.code[i]), D)
		end
	end

	------------------------------------------------------------------------
	-- dump constant pool from function prototype
	-- * bvalue(o), nvalue(o) and rawtsvalue(o) macros removed
	------------------------------------------------------------------------
	function luaU:DumpConstants(f, D)
		local n = f.sizek
		self:DumpInt(n, D)
		for i = 0, n - 1 do
			local o = f.k[i] -- TValue
			local tt = self:ttype(o)
			self:DumpChar(tt, D)
			if tt == self.LUA_TNIL then
			elseif tt == self.LUA_TBOOLEAN then
				self:DumpChar(o.value and 1 or 0, D)
			elseif tt == self.LUA_TNUMBER then
				self:DumpNumber(o.value, D)
			elseif tt == self.LUA_TSTRING then
				self:DumpString(o.value, D)
			else
				--lua_assert(0)  -- cannot happen
			end
		end
		n = f.sizep
		self:DumpInt(n, D)
		for i = 0, n - 1 do
			self:DumpFunction(f.p[i], f.source, D)
		end
	end

	------------------------------------------------------------------------
	-- dump debug information
	------------------------------------------------------------------------
	function luaU:DumpDebug(f, D)
		local n
		n = D.strip and 0 or f.sizelineinfo -- dump line information
		--was DumpVector
		self:DumpInt(n, D)
		for i = 0, n - 1 do
			self:DumpInt(f.lineinfo[i], D)
		end
		n = D.strip and 0 or f.sizelocvars -- dump local information
		self:DumpInt(n, D)
		for i = 0, n - 1 do
			self:DumpString(f.locvars[i].varname, D)
			self:DumpInt(f.locvars[i].startpc, D)
			self:DumpInt(f.locvars[i].endpc, D)
		end
		n = D.strip and 0 or f.sizeupvalues -- dump upvalue information
		self:DumpInt(n, D)
		for i = 0, n - 1 do
			self:DumpString(f.upvalues[i], D)
		end
	end

	------------------------------------------------------------------------
	-- dump child function prototypes from function prototype
	------------------------------------------------------------------------
	function luaU:DumpFunction(f, p, D)
		local source = f.source
		if source == p or D.strip then
			source = nil
		end
		self:DumpString(source, D)
		self:DumpInt(f.lineDefined, D)
		self:DumpInt(f.lastlinedefined, D)
		self:DumpChar(f.nups, D)
		self:DumpChar(f.numparams, D)
		self:DumpChar(f.is_vararg, D)
		self:DumpChar(f.maxstacksize, D)
		self:DumpCode(f, D)
		self:DumpConstants(f, D)
		self:DumpDebug(f, D)
	end

	------------------------------------------------------------------------
	-- dump Lua header section (some sizes hard-coded)
	------------------------------------------------------------------------
	function luaU:DumpHeader(D)
		local h = self:header()
		assert(#h == self.LUAC_HEADERSIZE) -- fixed buffer now an assert
		self:DumpBlock(h, D)
	end

	------------------------------------------------------------------------
	-- make header (from lundump.c)
	-- returns the header string
	------------------------------------------------------------------------
	function luaU:header()
		local x = 1
		return self.LUA_SIGNATURE
			.. string.char(
				self.LUAC_VERSION,
				self.LUAC_FORMAT,
				x, -- endianness (1=little)
				4, -- sizeof(int)
				4, -- sizeof(size_t)
				4, -- sizeof(Instruction)
				8, -- sizeof(lua_Number)
				0
			) -- is lua_Number integral?
	end

	------------------------------------------------------------------------
	-- dump Lua function as precompiled chunk
	-- (lua_State* L, const Proto* f, lua_Writer w, void* data, int strip)
	-- * w, data are created from make_setS, make_setF
	------------------------------------------------------------------------
	function luaU:dump(L, f, w, data, strip)
		local D = {} -- DumpState
		D.L = L
		D.write = w
		D.data = data
		D.strip = strip
		D.status = 0
		self:DumpHeader(D)
		self:DumpFunction(f, nil, D)
		-- added: for a chunk writer writing to a file, this final call with
		-- nil data is to indicate to the writer to close the file
		D.write(nil, D.data)
		return D.status
	end

	return luaU
end

-- ======================================================================
-- Lua VM module: VM/LuaX
-- ======================================================================
defs["VM/LuaX"] = function(script, require)
	--# selene: allow(incorrect_standard_library_use, multiple_statements, shadowing, unused_variable, empty_if, divide_by_zero, unbalanced_assignments)
	--[[--------------------------------------------------------------------

  llex.lua
  Lua lexical analyzer in Lua
  This file is part of Yueliang.

  Copyright (c) 2005-2006 Kein-Hong Man <khman@users.sf.net>
  The COPYRIGHT file describes the conditions
  under which this software may be distributed.

  See the ChangeLog for more information.

----------------------------------------------------------------------]]

	--[[--------------------------------------------------------------------
-- Notes:
-- * intended to 'imitate' llex.c code; performance is not a concern
-- * tokens are strings; code structure largely retained
-- * deleted stuff (compared to llex.c) are noted, comments retained
-- * nextc() returns the currently read character to simplify coding
--   here; next() in llex.c does not return anything
-- * compatibility code is marked with "--#" comments
--
-- Added:
-- * luaX:chunkid (function luaO_chunkid from lobject.c)
-- * luaX:str2d (function luaO_str2d from lobject.c)
-- * luaX.LUA_QS used in luaX:lexerror (from luaconf.h)
-- * luaX.LUA_COMPAT_LSTR in luaX:read_long_string (from luaconf.h)
-- * luaX.MAX_INT used in luaX:inclinenumber (from llimits.h)
-- Luau specific additions by ccuser44:
--   * Added Luau number handling
--   * Added post 5.1 string handling
--   * Added env localisation aiding for parser
--   * Made lexer pre-lex lex tree instead of using on-the-fly lexing.
--     Necessary for env localisation and more efficient than building
--     a parse tree (which would require full pre-lexing as well)
--
-- To use the lexer:
-- (1) luaX:init() to initialize the lexer
-- (2) luaX:setinput() to set the input stream to lex
-- (3) call luaX:next() or luaX:luaX:lookahead() to get tokens,
--     until "TK_EOS": luaX:next()
-- * since EOZ is returned as a string, be careful when regexp testing
--
-- Not implemented:
-- * luaX_newstring: not required by this Lua implementation
-- * buffer MAX_SIZET size limit (from llimits.h) test not implemented
--   in the interest of performance
-- * locale-aware number handling is largely redundant as Lua's
--   tonumber() function is already capable of this
--
-- Changed in 5.1.x:
-- * TK_NAME token order moved down
-- * string representation for TK_NAME, TK_NUMBER, TK_STRING changed
-- * token struct renamed to lower case (LS -> ls)
-- * LexState struct: removed nestlevel, added decpoint
-- * error message functions have been greatly simplified
-- * token2string renamed to luaX_tokens, exposed in llex.h
-- * lexer now handles all kinds of newlines, including CRLF
-- * shbang first line handling removed from luaX:setinput;
--   it is now done in lauxlib.c (luaL_loadfile)
-- * next(ls) macro renamed to nextc(ls) due to new luaX_next function
-- * EXTRABUFF and MAXNOCHECK removed due to lexer changes
-- * checkbuffer(ls, len) macro deleted
-- * luaX:read_numeral now has 3 support functions: luaX:trydecpoint,
--   luaX:buffreplace and (luaO_str2d from lobject.c) luaX:str2d
-- * luaX:read_numeral is now more promiscuous in slurping characters;
--   hexadecimal numbers was added, locale-aware decimal points too
-- * luaX:skip_sep is new; used by luaX:read_long_string
-- * luaX:read_long_string handles new-style long blocks, with some
--   optional compatibility code
-- * luaX:llex: parts changed to support new-style long blocks
-- * luaX:llex: readname functionality has been folded in
-- * luaX:llex: removed test for control characters
--
--------------------------------------------------------------------]]

	local luaZ = require(script and script.Parent.LuaZ or "LuaZ")

	local luaX = {}

	-- FIRST_RESERVED is not required as tokens are manipulated as strings
	-- TOKEN_LEN deleted; maximum length of a reserved word not needed

	------------------------------------------------------------------------
	-- "ORDER RESERVED" deleted; enumeration in one place: luaX.RESERVED
	------------------------------------------------------------------------

	-- terminal symbols denoted by reserved words: TK_AND to TK_WHILE
	-- other terminal symbols: TK_NAME to TK_EOS
	luaX.RESERVED = [[
TK_AND and
TK_BREAK break
TK_CONTINUE continue
TK_DO do
TK_ELSE else
TK_ELSEIF elseif
TK_END end
TK_FALSE false
TK_FOR for
TK_FUNCTION function
TK_IF if
TK_IN in
TK_LOCAL local
TK_NIL nil
TK_NOT not
TK_OR or
TK_REPEAT repeat
TK_RETURN return
TK_THEN then
TK_TRUE true
TK_UNTIL until
TK_WHILE while
TK_ASSIGN_ADD +=
TK_ASSIGN_SUB -=
TK_ASSIGN_MUL *=
TK_ASSIGN_DIV /=
TK_ASSIGN_MOD %=
TK_ASSIGN_POW ^=
TK_ASSIGN_CONCAT ..=
TK_CONCAT ..
TK_DOTS ...
TK_EQ ==
TK_GE >=
TK_LE <=
TK_NE ~=
TK_NAME <name>
TK_NUMBER <number>
TK_STRING <string>
TK_EOS <eof>]]

	-- NUM_RESERVED is not required; number of reserved words

	--[[--------------------------------------------------------------------
-- Instead of passing seminfo, the Token struct (e.g. ls.t) is passed
-- so that lexer functions can use its table element, ls.t.seminfo
--
-- SemInfo (struct no longer needed, a mixed-type value is used)
--
-- Token (struct of ls.t and ls.lookahead):
--   token  -- token symbol
--   seminfo  -- semantics information
--
-- LexState (struct of ls; ls is initialized by luaX:setinput):
--   current  -- current character (charint)
--   linenumber  -- input line counter
--   lastline  -- line of last token 'consumed'
--   t  -- current token (table: struct Token)
--   lookahead  -- look ahead token (table: struct Token)
--   fs  -- 'FuncState' is private to the parser
--   L -- LuaState
--   z  -- input stream
--   buff  -- buffer for tokens
--   source  -- current source name
--   decpoint -- locale decimal point
--   nestlevel  -- level of nested non-terminals
----------------------------------------------------------------------]]

	-- luaX.tokens (was luaX_tokens) is now a hash; see luaX:init

	luaX.MAXSRC = 80
	luaX.MAX_INT = 2147483645 -- constants from elsewhere (see above)
	luaX.LUA_QS = "'%s'"
	luaX.LUA_COMPAT_LSTR = 1
	--luaX.MAX_SIZET = 4294967293

	------------------------------------------------------------------------
	-- LuaU specific constants
	-- * luaX.DEOP: Tokens that cause env deoptimisation
	-- * luaX.GLOBALVARS: Tokens that are globals in the env
	------------------------------------------------------------------------
	luaX.DEOP = {
		["getf" .. "env"] = true,
		["setf" .. "env"] = true,
		["_" .. "ENV"] = true,
	}
	luaX.GLOBALVARS = [[
_G _VERSION

assert collectgarbage dofile error getmetatable ipairs
load loadfile module next pairs pcall
print rawequal rawget rawset require select
setmetatable tonumber tostring type unpack xpcall
newproxy gcinfo warn

game plugin script shared workspace

coroutine debug io math os package
string table bit32 utf8

DebuggerManager delay PluginManager settings spawn tick
time UserSettings wait

task

Axes BrickColor CatalogSearchParams CFrame Color3 ColorSequence
ColorSequenceKeypoint DateTime DockWidgetPluginGuiInfo Enum Faces FloatCurveKey
Font Instance NumberRange NumberSequence NumberSequenceKeypoint OverlapParams
PathWaypoint PhysicalProperties Random Ray RaycastParams Rect
Region3 Region3int16 RotationCurveKey SharedTable TweenInfo UDim
UDim2 Vector2 Vector2int16 Vector3 Vector3int16
]]

	------------------------------------------------------------------------
	-- initialize lexer
	-- * original luaX_init has code to create and register token strings
	-- * luaX.tokens: TK_* -> token
	-- * luaX.enums:  token -> TK_* (used in luaX:llex)
	------------------------------------------------------------------------
	function luaX:init()
		local tokens, enums, globalvars = {}, {}, {}
		for v in string.gmatch(self.RESERVED, "[^\n]+") do
			local _, _, tok, str = string.find(v, "(%S+)%s+(%S+)")
			tokens[tok] = str
			enums[str] = tok
		end
		for v in string.gmatch(self.GLOBALVARS, "[^%s]+") do
			globalvars[v] = true
		end
		self.tokens = tokens
		self.enums = enums
		self.globalvars = globalvars
	end

	------------------------------------------------------------------------
	-- returns a suitably-formatted chunk name or id
	-- * from lobject.c, used in llex.c and ldebug.c
	-- * the result, out, is returned (was first argument)
	------------------------------------------------------------------------
	function luaX:chunkid(source, bufflen)
		local out
		local first = string.sub(source, 1, 1)
		if first == "=" then
			out = string.sub(source, 2, bufflen) -- remove first char
		else -- out = "source", or "...source"
			if first == "@" then
				source = string.sub(source, 2) -- skip the '@'
				bufflen = bufflen - #" '...' "
				local l = #source
				out = ""
				if l > bufflen then
					source = string.sub(source, 1 + l - bufflen) -- get last part of file name
					out = out .. "..."
				end
				out = out .. source
			else -- out = [string "string"]
				local len = string.find(source, "[\n\r]") -- stop at first newline
				len = len and (len - 1) or #source
				bufflen = bufflen - #' [string "..."] '
				if len > bufflen then
					len = bufflen
				end
				out = '[string "'
				if len < #source then -- must truncate?
					out = out .. string.sub(source, 1, len) .. "..."
				else
					out = out .. source
				end
				out = out .. '"]'
			end
		end
		return out
	end

	--[[--------------------------------------------------------------------
-- Support functions for lexer
-- * all lexer errors eventually reaches lexerror:
     syntaxerror -> lexerror
----------------------------------------------------------------------]]

	------------------------------------------------------------------------
	-- look up token and return keyword if found (also called by parser)
	------------------------------------------------------------------------
	function luaX:token2str(ls, token)
		if string.sub(token, 1, 3) ~= "TK_" then
			if string.find(token, "%c") then
				return string.format("char(%d)", string.byte(token))
			end
			return token
		else
		end
		return self.tokens[token]
	end

	------------------------------------------------------------------------
	-- throws a lexer error
	-- * txtToken has been made local to luaX:lexerror
	-- * can't communicate LUA_ERRSYNTAX, so it is unimplemented
	------------------------------------------------------------------------
	function luaX:lexerror(ls, msg, token)
		local function txtToken(ls, token)
			if token == "TK_NAME" or token == "TK_STRING" or token == "TK_NUMBER" then
				return ls.buff
			else
				return self:token2str(ls, token)
			end
		end
		local buff = self:chunkid(ls.source, self.MAXSRC)
		local msg = string.format("%s:%d: %s", buff, ls.linenumber, msg)
		if token then
			msg = string.format("%s near " .. self.LUA_QS, msg, txtToken(ls, token))
		end
		-- luaD_throw(ls->L, LUA_ERRSYNTAX)
		error(msg)
	end

	------------------------------------------------------------------------
	-- throws a syntax error (mainly called by parser)
	-- * ls.t.token has to be set by the function calling luaX:llex
	--   (see luaX:next and luaX:lookahead elsewhere in this file)
	------------------------------------------------------------------------
	function luaX:syntaxerror(ls, msg)
		self:lexerror(ls, msg, ls.t.token)
	end

	------------------------------------------------------------------------
	-- move on to next line
	------------------------------------------------------------------------
	function luaX:currIsNewline(ls)
		return ls.current == "\n" or ls.current == "\r"
	end

	function luaX:inclinenumber(ls)
		local old = ls.current
		-- lua_assert(currIsNewline(ls))
		self:nextc(ls) -- skip '\n' or '\r'
		if self:currIsNewline(ls) and ls.current ~= old then
			self:nextc(ls) -- skip '\n\r' or '\r\n'
		end
		ls.linenumber = ls.linenumber + 1
		if ls.linenumber >= self.MAX_INT then
			self:syntaxerror(ls, "chunk has too many lines")
		end
	end

	------------------------------------------------------------------------
	-- initializes an input stream for lexing
	-- * if ls (the lexer state) is passed as a table, then it is filled in,
	--   otherwise it has to be retrieved as a return value
	-- * LUA_MINBUFFER not used; buffer handling not required any more
	------------------------------------------------------------------------
	function luaX:setinput(L, ls, z, source)
		if not ls then
			ls = {}
		end -- create struct
		if not ls.lookahead then
			ls.lookahead = {}
		end
		if not ls.t then
			ls.t = {}
		end
		ls.decpoint = "."
		ls.L = L
		ls.lookahead.token = "TK_EOS" -- no look-ahead token
		ls.z = z
		ls.fs = nil
		ls.linenumber = 1
		ls.lastline = 1
		ls.source = source
		ls.safeenv = true
		ls.usedglobals = {}
		self:nextc(ls) -- read first char
	end

	--[[--------------------------------------------------------------------
-- LEXICAL ANALYZER
----------------------------------------------------------------------]]

	------------------------------------------------------------------------
	-- checks if current character read is found in the set 'set'
	------------------------------------------------------------------------
	function luaX:check_next(ls, set)
		if not string.find(set, ls.current, 1, 1) then
			return false
		end
		self:save_and_next(ls)
		return true
	end

	------------------------------------------------------------------------
	-- retrieve next token, checking the lookahead buffer if necessary
	-- * note that the macro next(ls) in llex.c is now luaX:nextc
	-- * utilized used in lparser.c (various places)
	------------------------------------------------------------------------
	function luaX:next(ls)
		ls.lastline = ls.linenumber
		if ls.lookahead.token ~= "TK_EOS" then -- is there a look-ahead token?
			-- this must be copy-by-value
			ls.t.seminfo = ls.lookahead.seminfo -- use this one
			ls.t.token = ls.lookahead.token
			ls.lookahead.token = "TK_EOS" -- and discharge it
		else
			ls.t.token, ls.t.seminfo, ls.linenumber = self:poptk(ls) -- read next token
		end
	end

	------------------------------------------------------------------------
	-- fill in the lookahead buffer
	-- * utilized used in lparser.c:constructor
	-- * Does currently nothing because of lexer caching
	------------------------------------------------------------------------
	function luaX:lookahead(ls)
		-- lua_assert(ls.lookahead.token == "TK_EOS")
		ls.lookahead.token, ls.lookahead.seminfo, ls.lookahead.linenumber = self:poptk(ls) --self:llex(ls, ls.lookahead)
	end

	------------------------------------------------------------------------
	-- gets the next character and returns it
	-- * this is the next() macro in llex.c; see notes at the beginning
	------------------------------------------------------------------------
	function luaX:nextc(ls)
		local c = luaZ:zgetc(ls.z)
		ls.current = c
		return c
	end

	------------------------------------------------------------------------
	-- saves the given character into the token buffer
	-- * buffer handling code removed, not used in this implementation
	-- * test for maximum token buffer length not used, makes things faster
	------------------------------------------------------------------------

	function luaX:save(ls, c)
		local buff = ls.buff
		-- if you want to use this, please uncomment luaX.MAX_SIZET further up
		--if #buff > self.MAX_SIZET then
		--  self:lexerror(ls, "lexical element too long")
		--end
		ls.buff = buff .. c
	end

	------------------------------------------------------------------------
	-- save current character into token buffer, grabs next character
	-- * like luaX:nextc, returns the character read for convenience
	------------------------------------------------------------------------
	function luaX:save_and_next(ls)
		self:save(ls, ls.current)
		return self:nextc(ls)
	end

	------------------------------------------------------------------------
	-- LUA_NUMBER
	-- * luaX:read_numeral is the main lexer function to read a number
	-- * luaX:str2d, luaX:buffreplace, luaX:trydecpoint are support functions
	------------------------------------------------------------------------

	------------------------------------------------------------------------
	-- string to number converter (was luaO_str2d from lobject.c)
	-- * returns the number, nil if fails (originally returns a boolean)
	-- * conversion function originally lua_str2number(s,p), a macro which
	--   maps to the strtod() function by default (from luaconf.h)
	-- * ccuser44 was here to add support for binary intiger constants and
	--   intiger decimal seperators
	------------------------------------------------------------------------
	function luaX:str2d(s)
		-- Support for Luau decimal seperators for integer literals
		if string.match(string.lower(s), "[^b%da-f_]_") or string.match(string.lower(s), "_[^%da-f_]") then
			return nil
		end
		s = string.gsub(s, "_", "")

		local result = tonumber(s)
		if result then
			return result
		end
		-- conversion failed

		if string.lower(string.sub(s, 1, 2)) == "0x" then -- maybe an hexadecimal constant?
			result = tonumber(s, 16)
			if result then
				return result
			end -- most common case
		-- Was: invalid trailing characters?
		-- In C, this function then skips over trailing spaces.
		-- true is returned if nothing else is found except for spaces.
		-- If there is still something else, then it returns a false.
		-- All this is not necessary using Lua's tonumber.
		elseif string.lower(string.sub(s, 1, 2)) == "0b" then -- binary intiger constants
			if string.match(string.sub(s, 3), "[^01]") then
				return nil
			end

			local bin = string.reverse(string.sub(s, 3))
			local sum = 0

			for i = 1, string.len(bin) do
				sum = sum + bit32.lshift(string.sub(bin, i, i) == "1" and 1 or 0, i - 1)
			end

			return sum
		end
		return nil
	end

	------------------------------------------------------------------------
	-- single-character replacement, for locale-aware decimal points
	------------------------------------------------------------------------
	function luaX:buffreplace(ls, from, to)
		local result, buff = "", ls.buff
		for p = 1, #buff do
			local c = string.sub(buff, p, p)
			if c == from then
				c = to
			end
			result = result .. c
		end
		ls.buff = result
	end

	------------------------------------------------------------------------
	-- Attempt to convert a number by translating '.' decimal points to
	-- the decimal point character used by the current locale. This is not
	-- needed in Yueliang as Lua's tonumber() is already locale-aware.
	-- Instead, the code is here in case the user implements localeconv().
	------------------------------------------------------------------------
	function luaX:trydecpoint(ls, Token)
		-- format error: try to update decimal point separator
		local old = ls.decpoint
		-- translate the following to Lua if you implement localeconv():
		-- struct lconv *cv = localeconv();
		-- ls->decpoint = (cv ? cv->decimal_point[0] : '.');
		self:buffreplace(ls, old, ls.decpoint) -- try updated decimal separator
		local seminfo = self:str2d(ls.buff)
		Token.seminfo = seminfo
		if not seminfo then
			-- format error with correct decimal point: no more options
			self:buffreplace(ls, ls.decpoint, ".") -- undo change (for error message)
			self:lexerror(ls, "malformed number", "TK_NUMBER")
		end
	end

	------------------------------------------------------------------------
	-- main number conversion function
	-- * "^%w$" needed in the scan in order to detect "EOZ"
	------------------------------------------------------------------------
	function luaX:read_numeral(ls, Token)
		-- lua_assert(string.find(ls.current, "%d"))
		repeat
			self:save_and_next(ls)
		until string.find(ls.current, "%D") and ls.current ~= "."
		if self:check_next(ls, "Ee") then -- 'E'?
			self:check_next(ls, "+-") -- optional exponent sign
		end
		while string.find(ls.current, "^%w$") or ls.current == "_" do
			self:save_and_next(ls)
		end
		self:buffreplace(ls, ".", ls.decpoint) -- follow locale for decimal point
		local seminfo = self:str2d(ls.buff)
		Token.seminfo = seminfo
		if not seminfo then -- format error?
			self:trydecpoint(ls, Token) -- try to update decimal point separator
		end
	end

	------------------------------------------------------------------------
	-- count separators ("=") in a long string delimiter
	-- * used by luaX:read_long_string
	------------------------------------------------------------------------
	function luaX:skip_sep(ls)
		local count = 0
		local s = ls.current
		-- lua_assert(s == "[" or s == "]")
		self:save_and_next(ls)
		while ls.current == "=" do
			self:save_and_next(ls)
			count = count + 1
		end
		return (ls.current == s) and count or -count - 1
	end

	------------------------------------------------------------------------
	-- reads a long string or long comment
	------------------------------------------------------------------------
	function luaX:read_long_string(ls, Token, sep)
		local cont = 0
		self:save_and_next(ls) -- skip 2nd '['
		if self:currIsNewline(ls) then -- string starts with a newline?
			self:inclinenumber(ls) -- skip it
		end
		while true do
			local c = ls.current
			if c == "EOZ" then
				self:lexerror(ls, Token and "unfinished long string" or "unfinished long comment", "TK_EOS")
			elseif c == "[" then
				--# compatibility code start
				if self.LUA_COMPAT_LSTR then
					if self:skip_sep(ls) == sep then
						self:save_and_next(ls) -- skip 2nd '['
						cont = cont + 1
						--# compatibility code start
						if self.LUA_COMPAT_LSTR == 1 then
							if sep == 0 then
								self:lexerror(ls, "nesting of [[...]] is deprecated", "[")
							end
						end
						--# compatibility code end
					end
				end
			--# compatibility code end
			elseif c == "]" then
				if self:skip_sep(ls) == sep then
					self:save_and_next(ls) -- skip 2nd ']'
					--# compatibility code start
					if self.LUA_COMPAT_LSTR and self.LUA_COMPAT_LSTR == 2 then
						cont = cont - 1
						if sep == 0 and cont >= 0 then
							break
						end
					end
					--# compatibility code end
					break
				end
			elseif self:currIsNewline(ls) then
				self:save(ls, "\n")
				self:inclinenumber(ls)
				if not Token then
					ls.buff = ""
				end -- avoid wasting space
			else -- default
				if Token then
					self:save_and_next(ls)
				else
					self:nextc(ls)
				end
			end --if c
		end --while
		if Token then
			local p = 3 + sep
			Token.seminfo = string.sub(ls.buff, p, -p)
		end
	end

	------------------------------------------------------------------------
	-- reads a string
	-- * has been restructured significantly compared to the original C code
	-- * ccuser44 was here to add support for UTF8 string literals,
	-- hex numerical string literals and the \z string literal
	------------------------------------------------------------------------

	function luaX:read_string(ls, del, Token)
		self:save_and_next(ls)
		while ls.current ~= del do
			local c = ls.current
			if c == "EOZ" then
				self:lexerror(ls, "unfinished string", "TK_EOS")
			elseif self:currIsNewline(ls) then
				self:lexerror(ls, "unfinished string", "TK_STRING")
			elseif c == "\\" then
				c = self:nextc(ls) -- do not save the '\'
				if self:currIsNewline(ls) then -- go through
					self:save(ls, "\n")
					self:inclinenumber(ls)
				elseif c ~= "EOZ" then -- will raise an error next loop
					-- escapes handling greatly simplified here:
					local i = string.find("abfnrtv", c, 1, 1)
					if i then
						self:save(ls, string.sub("\a\b\f\n\r\t\v", i, i))
						self:nextc(ls)
					elseif c == "u" then -- UTF8 string literal
						assert(utf8 and utf8.char, "No utf8 library found! Cannot decode UTF8 string literal!")

						if self:nextc(ls) ~= "{" then
							self:lexerror("Sounds like a skill issue", "TK_STRING")
						end

						local unicodeCharacter = ""

						while true do
							c = self:nextc(ls)

							if c == "}" then
								break
							elseif string.match(c, "%x") then
								unicodeCharacter = unicodeCharacter .. c
							else
								self:lexerror(
									string.format(
										"Invalid unicode character sequence. Expected alphanumeric character, got %s. Did you forget to close the code sequence with a curly bracket?",
										c
									),
									"TK_STRING"
								)
							end
						end

						if not tonumber(unicodeCharacter, 16) or not utf8.char(tonumber(unicodeCharacter, 16)) then
							self:lexerror(
								string.format(
									"Invalid UTF8 char %s. Expected a valid UTF8 character code",
									unicodeCharacter
								),
								"TK_STRING"
							)
						else
							self:save(ls, utf8.char(tonumber(unicodeCharacter)))
						end
					elseif string.lower(c) == "x" then -- Hex numeral literal
						local hexNum = self:nextc(ls) .. self:nextc(ls)

						if not string.match(string.upper(hexNum), "%x") then
							self:lexerror(
								string.format(
									"Invalid hex string literal. Expected valid string literal, got %s",
									hexNum
								),
								"TK_STRING"
							)
						else
							self:save(ls, string.char(tonumber(hexNum, 16)))
						end
					elseif string.lower(c) == "z" then -- Support \z string literal. I'm not sure why you would want to use this
						local c = luaX:nextc(ls)

						if c == del then
							break
						else
							self:save(ls, c)
						end
					elseif not string.find(c, "%d") then
						self:save_and_next(ls) -- handles \\, \", \', and \?
					else -- \xxx
						c, i = 0, 0
						repeat
							c = 10 * c + ls.current
							self:nextc(ls)
							i = i + 1
						until i >= 3 or not string.find(ls.current, "%d")
						if c > 255 then -- UCHAR_MAX
							self:lexerror(ls, "escape sequence too large", "TK_STRING")
						end
						self:save(ls, string.char(c))
					end
				end
			else
				self:save_and_next(ls)
			end --if c
		end --while
		self:save_and_next(ls) -- skip delimiter
		Token.seminfo = string.sub(ls.buff, 2, -2)
	end

	------------------------------------------------------------------------
	-- lexer cache
	-- * Pre-lex the whole lex tree and then cache it
	--   Allow global optimisation by scanning all lex tokens before parsing
	------------------------------------------------------------------------

	function luaX:poptk(ls)
		if ls.lexercache then
			local tkdata = ls.lexercache
			local data = tkdata[tkdata.n]
			tkdata.n, tkdata[tkdata.n] = tkdata.n - 1, nil

			return data.type or "TK_EOS", data.seminfo or "", data.line
		end

		-- Generate lex tree stack
		local tkdata = {}
		ls.lexercache = tkdata
		while true do
			local type = luaX:llex(ls, ls.t)

			table.insert(tkdata, {
				type = type,
				seminfo = ls.t.seminfo,
				line = ls.linenumber,
			})

			if type == "TK_EOS" then
				break
			end
		end

		-- Reverse lex tree stack
		local len = #tkdata
		tkdata.n = len
		ls.linenumber, ls.lastline, ls.lookahead.token = 1, 1, "TK_EOS"
		for i = 1, math.floor(len / 2) do
			local j = len - i + 1
			tkdata[i], tkdata[j] = tkdata[j], tkdata[i]
		end

		-- Ugly hack to support global localisation without parser logic
		-- TODO: Switch to parser logic LOCALEXP(name) = GLOBALEXP(name), ...
		local usedglobals = ls.usedglobals
		if ls.safeenv and #usedglobals > 0 then
			for i = #usedglobals, 1, -1 do
				tkdata.n = tkdata.n + 2
				tkdata[tkdata.n - 1], tkdata[tkdata.n] =
					{
						type = "TK_NAME",
						seminfo = usedglobals[i],
						line = 1,
					}, {
						type = ",",
						seminfo = ",",
						line = 1,
					}
			end
			tkdata[tkdata.n] = {
				type = "=",
				seminfo = "=",
				line = 1,
			}
			for i = #usedglobals, 1, -1 do
				tkdata.n = tkdata.n + 2
				tkdata[tkdata.n - 1], tkdata[tkdata.n] =
					{
						type = "TK_NAME",
						seminfo = usedglobals[i],
						line = 1,
					}, {
						type = ",",
						seminfo = ",",
						line = 1,
					}
			end
			tkdata[tkdata.n] = {
				type = "TK_LOCAL",
				seminfo = "local",
				line = 1,
			}
		end

		return self:poptk(ls)
	end

	------------------------------------------------------------------------
	-- main lexer function
	------------------------------------------------------------------------
	function luaX:llex(ls, Token)
		ls.buff = ""
		while true do
			local c = ls.current
			----------------------------------------------------------------
			if self:currIsNewline(ls) then
				self:inclinenumber(ls)
			----------------------------------------------------------------
			elseif c == "-" then
				c = self:nextc(ls)
				if c == "=" then
					self:nextc(ls)
					return "TK_ASSIGN_SUB" -- Luau Compound
				elseif c ~= "-" then
					return "-"
				end
				-- else is a comment
				local sep = -1
				if self:nextc(ls) == "[" then
					sep = self:skip_sep(ls)
					ls.buff = "" -- 'skip_sep' may dirty the buffer
				end
				if sep >= 0 then
					self:read_long_string(ls, nil, sep) -- long comment
					ls.buff = ""
				else -- else short comment
					while not self:currIsNewline(ls) and ls.current ~= "EOZ" do
						self:nextc(ls)
					end
				end
			----------------------------------------------------------------
			elseif c == "[" then
				local sep = self:skip_sep(ls)
				if sep >= 0 then
					self:read_long_string(ls, Token, sep)
					return "TK_STRING"
				elseif sep == -1 then
					return "["
				else
					self:lexerror(ls, "invalid long string delimiter", "TK_STRING")
				end
			---------------------Luau Compound Start------------------------
			elseif c == "+" then
				c = self:nextc(ls)
				if c ~= "=" then
					return "+"
				else
					self:nextc(ls)
					return "TK_ASSIGN_ADD"
				end
			----------------------------------------------------------------
			elseif c == "*" then
				c = self:nextc(ls)
				if c ~= "=" then
					return "*"
				else
					self:nextc(ls)
					return "TK_ASSIGN_MUL"
				end
			----------------------------------------------------------------
			elseif c == "/" then
				c = self:nextc(ls)
				if c ~= "=" then
					return "/"
				else
					self:nextc(ls)
					return "TK_ASSIGN_DIV"
				end
			----------------------------------------------------------------
			elseif c == "%" then
				c = self:nextc(ls)
				if c ~= "=" then
					return "%"
				else
					self:nextc(ls)
					return "TK_ASSIGN_MOD"
				end
			----------------------------------------------------------------
			elseif c == "^" then
				c = self:nextc(ls)
				if c ~= "=" then
					return "^"
				else
					self:nextc(ls)
					return "TK_ASSIGN_POW"
				end
			----------------------------------------------------------------
			--             TODO: TK_ASSIGN_CONCAT support                 --
			----------------------Luau Compound End-------------------------
			elseif c == "=" then
				c = self:nextc(ls)
				if c ~= "=" then
					return "="
				else
					self:nextc(ls)
					return "TK_EQ"
				end
			----------------------------------------------------------------
			elseif c == "<" then
				c = self:nextc(ls)
				if c ~= "=" then
					return "<"
				else
					self:nextc(ls)
					return "TK_LE"
				end
			----------------------------------------------------------------
			elseif c == ">" then
				c = self:nextc(ls)
				if c ~= "=" then
					return ">"
				else
					self:nextc(ls)
					return "TK_GE"
				end
			----------------------------------------------------------------
			elseif c == "~" then
				c = self:nextc(ls)
				if c ~= "=" then
					return "~"
				else
					self:nextc(ls)
					return "TK_NE"
				end
			----------------------------------------------------------------
			elseif c == '"' or c == "'" then
				self:read_string(ls, c, Token)
				return "TK_STRING"
			----------------------------------------------------------------
			elseif c == "." then
				c = self:save_and_next(ls)
				if self:check_next(ls, ".") then
					if self:check_next(ls, ".") then
						return "TK_DOTS" -- ...
					else
						return "TK_CONCAT" -- ..
					end
				elseif not string.find(c, "%d") then
					return "."
				else
					self:read_numeral(ls, Token)
					return "TK_NUMBER"
				end
			----------------------------------------------------------------
			elseif c == "EOZ" then
				return "TK_EOS"
			----------------------------------------------------------------
			else -- default
				if string.find(c, "%s") then
					-- lua_assert(self:currIsNewline(ls))
					self:nextc(ls)
				elseif string.find(c, "%d") then
					self:read_numeral(ls, Token)
					return "TK_NUMBER"
				elseif string.find(c, "[_%a]") then
					-- identifier or reserved word
					repeat
						c = self:save_and_next(ls)
					until c == "EOZ" or not string.find(c, "[_%w]")
					local ts = ls.buff
					local tok = self.enums[ts]
					if tok then
						return tok
					end -- reserved word?

					-- Global optimisation helper
					if self.DEOP[ts] then
						ls.safeenv = false
					elseif self.globalvars[ts] and not table.find(ls.usedglobals, ts) then
						table.insert(ls.usedglobals, ts)
					end

					Token.seminfo = ts
					return "TK_NAME"
				else
					self:nextc(ls)
					return c -- single-char tokens (+ - / ...)
				end
				----------------------------------------------------------------
			end --if c
		end --while
	end

	return luaX
end

-- ======================================================================
-- Lua VM module: VM/LuaY
-- ======================================================================
defs["VM/LuaY"] = function(script, require)
	--# selene: allow(incorrect_standard_library_use, multiple_statements, shadowing, unused_variable, empty_if, divide_by_zero, unbalanced_assignments)
	--[[--------------------------------------------------------------------

  lparser.lua
  Lua 5 parser in Lua
  This file is part of Yueliang.

  Copyright (c) 2005-2007 Kein-Hong Man <khman@users.sf.net>
  The COPYRIGHT file describes the conditions
  under which this software may be distributed.

  See the ChangeLog for more information.

----------------------------------------------------------------------]]

	--[[--------------------------------------------------------------------
-- Notes:
-- * some unused C code that were not converted are kept as comments
-- * LUA_COMPAT_VARARG option changed into a comment block
-- * for value/size specific code added, look for 'NOTE: '
--
-- Not implemented:
-- * luaX_newstring not needed by this Lua implementation
-- * luaG_checkcode() in assert is not currently implemented
--
-- Added:
-- * some constants added from various header files
-- * luaY.LUA_QS used in error_expected, check_match (from luaconf.h)
-- * luaY:LUA_QL needed for error messages (from luaconf.h)
-- * luaY:growvector (from lmem.h) -- skeleton only, limit checking
-- * luaY.SHRT_MAX (from <limits.h>) for registerlocalvar
-- * luaY:newproto (from lfunc.c)
-- * luaY:int2fb (from lobject.c)
-- * NOTE: HASARG_MASK, for implementing a VARARG_HASARG bit operation
-- * NOTE: value-specific code for VARARG_NEEDSARG to replace a bitop
--
-- Changed in 5.1.x:
-- * various code changes are not detailed...
-- * names of constants may have changed, e.g. added a LUAI_ prefix
-- * struct expkind: added VKNUM, VVARARG; VCALL's info changed?
-- * struct expdesc: added nval
-- * struct FuncState: upvalues data type changed to upvaldesc
-- * macro hasmultret is new
-- * function checklimit moved to parser from lexer
-- * functions anchor_token, errorlimit, checknext are new
-- * checknext is new, equivalent to 5.0.x's check, see check too
-- * luaY:next and luaY:lookahead moved to lexer
-- * break keyword no longer skipped in luaY:breakstat
-- * function new_localvarstr replaced by new_localvarliteral
-- * registerlocalvar limits local variables to SHRT_MAX
-- * create_local deleted, new_localvarliteral used instead
-- * constant LUAI_MAXUPVALUES increased to 60
-- * constants MAXPARAMS, LUA_MAXPARSERLEVEL, MAXSTACK removed
-- * function interface changed: singlevaraux, singlevar
-- * enterlevel and leavelevel uses nCcalls to track call depth
-- * added a name argument to main entry function, luaY:parser
-- * function luaY_index changed to yindex
-- * luaY:int2fb()'s table size encoding format has been changed
-- * luaY:log2() no longer needed for table constructors
-- * function code_params deleted, functionality folded in parlist
-- * vararg flags handling (is_vararg) changes; also see VARARG_*
-- * LUA_COMPATUPSYNTAX section for old-style upvalues removed
-- * repeatstat() calls chunk() instead of block()
-- * function interface changed: cond, test_then_block
-- * while statement implementation considerably simplified; MAXEXPWHILE
--   and EXTRAEXP no longer required, no limits to the complexity of a
--   while condition
-- * repeat, forbody statement implementation has major changes,
--   mostly due to new scoping behaviour of local variables
-- * OPR_MULT renamed to OPR_MUL
----------------------------------------------------------------------]]

	--requires luaP, luaX, luaK
	local luaY = {}
	local luaX = require(script and script.Parent.LuaX or "LuaX")
	local luaK = require(script and script.Parent.LuaK or "LuaK")(luaY)
	local luaP = require(script and script.Parent.LuaP or "LuaP")

	--[[--------------------------------------------------------------------
-- Expression descriptor
-- * expkind changed to string constants; luaY:assignment was the only
--   function to use a relational operator with this enumeration
-- VVOID       -- no value
-- VNIL        -- no value
-- VTRUE       -- no value
-- VFALSE      -- no value
-- VK          -- info = index of constant in 'k'
-- VKNUM       -- nval = numerical value
-- VLOCAL      -- info = local register
-- VUPVAL,     -- info = index of upvalue in 'upvalues'
-- VGLOBAL     -- info = index of table; aux = index of global name in 'k'
-- VINDEXED    -- info = table register; aux = index register (or 'k')
-- VJMP        -- info = instruction pc
-- VRELOCABLE  -- info = instruction pc
-- VNONRELOC   -- info = result register
-- VCALL       -- info = instruction pc
-- VVARARG     -- info = instruction pc
} ----------------------------------------------------------------------]]

	--[[--------------------------------------------------------------------
-- * expdesc in Lua 5.1.x has a union u and another struct s; this Lua
--   implementation ignores all instances of u and s usage
-- struct expdesc:
--   k  -- (enum: expkind)
--   info, aux -- (int, int)
--   nval -- (lua_Number)
--   t  -- patch list of 'exit when true'
--   f  -- patch list of 'exit when false'
----------------------------------------------------------------------]]

	--[[--------------------------------------------------------------------
-- struct upvaldesc:
--   k  -- (lu_byte)
--   info -- (lu_byte)
----------------------------------------------------------------------]]

	--[[--------------------------------------------------------------------
-- state needed to generate code for a given function
-- struct FuncState:
--   f  -- current function header (table: Proto)
--   h  -- table to find (and reuse) elements in 'k' (table: Table)
--   prev  -- enclosing function (table: FuncState)
--   ls  -- lexical state (table: LexState)
--   L  -- copy of the Lua state (table: lua_State)
--   bl  -- chain of current blocks (table: BlockCnt)
--   pc  -- next position to code (equivalent to 'ncode')
--   lasttarget   -- 'pc' of last 'jump target'
--   jpc  -- list of pending jumps to 'pc'
--   freereg  -- first free register
--   nk  -- number of elements in 'k'
--   np  -- number of elements in 'p'
--   nlocvars  -- number of elements in 'locvars'
--   nactvar  -- number of active local variables
--   upvalues[LUAI_MAXUPVALUES]  -- upvalues (table: upvaldesc)
--   actvar[LUAI_MAXVARS]  -- declared-variable stack
----------------------------------------------------------------------]]

	------------------------------------------------------------------------
	-- constants used by parser
	-- * picks up duplicate values from luaX if required
	------------------------------------------------------------------------

	luaY.LUA_QS = luaX.LUA_QS or "'%s'" -- (from luaconf.h)

	luaY.SHRT_MAX = 32767 -- (from <limits.h>)
	luaY.LUAI_MAXVARS = 200 -- (luaconf.h)
	luaY.LUAI_MAXUPVALUES = 60 -- (luaconf.h)
	luaY.MAX_INT = luaX.MAX_INT or 2147483645 -- (from llimits.h)
	-- * INT_MAX-2 for 32-bit systems
	luaY.LUAI_MAXCCALLS = 200 -- (from luaconf.h)

	luaY.VARARG_HASARG = 1 -- (from lobject.h)
	-- NOTE: HASARG_MASK is value-specific
	luaY.HASARG_MASK = 2 -- this was added for a bitop in parlist()
	luaY.VARARG_ISVARARG = 2
	-- NOTE: there is some value-specific code that involves VARARG_NEEDSARG
	luaY.VARARG_NEEDSARG = 4

	luaY.LUA_MULTRET = -1 -- (lua.h)

	--[[--------------------------------------------------------------------
-- other functions
----------------------------------------------------------------------]]

	------------------------------------------------------------------------
	-- LUA_QL describes how error messages quote program elements.
	-- CHANGE it if you want a different appearance. (from luaconf.h)
	------------------------------------------------------------------------
	function luaY:LUA_QL(x)
		return "'" .. x .. "'"
	end

	------------------------------------------------------------------------
	-- this is a stripped-down luaM_growvector (from lmem.h) which is a
	-- macro based on luaM_growaux (in lmem.c); all the following does is
	-- reproduce the size limit checking logic of the original function
	-- so that error behaviour is identical; all arguments preserved for
	-- convenience, even those which are unused
	-- * set the t field to nil, since this originally does a sizeof(t)
	-- * size (originally a pointer) is never updated, their final values
	--   are set by luaY:close_func(), so overall things should still work
	------------------------------------------------------------------------
	function luaY:growvector(L, v, nelems, size, t, limit, e)
		if nelems >= limit then
			error(e) -- was luaG_runerror
		end
	end

	------------------------------------------------------------------------
	-- initialize a new function prototype structure (from lfunc.c)
	-- * used only in open_func()
	------------------------------------------------------------------------
	function luaY:newproto(L)
		local f = {} -- Proto
		-- luaC_link(L, obj2gco(f), LUA_TPROTO); /* GC */
		f.k = {}
		f.sizek = 0
		f.p = {}
		f.sizep = 0
		f.code = {}
		f.sizecode = 0
		f.sizelineinfo = 0
		f.sizeupvalues = 0
		f.nups = 0
		f.upvalues = {}
		f.numparams = 0
		f.is_vararg = 0
		f.maxstacksize = 0
		f.lineinfo = {}
		f.sizelocvars = 0
		f.locvars = {}
		f.lineDefined = 0
		f.lastlinedefined = 0
		f.source = nil
		return f
	end

	------------------------------------------------------------------------
	-- converts an integer to a "floating point byte", represented as
	-- (eeeeexxx), where the real value is (1xxx) * 2^(eeeee - 1) if
	-- eeeee != 0 and (xxx) otherwise.
	------------------------------------------------------------------------
	function luaY:int2fb(x)
		local e = 0 -- exponent
		while x >= 16 do
			x = math.floor((x + 1) / 2)
			e = e + 1
		end
		if x < 8 then
			return x
		else
			return ((e + 1) * 8) + (x - 8)
		end
	end

	--[[--------------------------------------------------------------------
-- parser functions
----------------------------------------------------------------------]]

	------------------------------------------------------------------------
	-- true of the kind of expression produces multiple return values
	------------------------------------------------------------------------
	function luaY:hasmultret(k)
		return k == "VCALL" or k == "VVARARG"
	end

	------------------------------------------------------------------------
	-- convenience function to access active local i, returns entry
	------------------------------------------------------------------------
	function luaY:getlocvar(fs, i)
		return fs.f.locvars[fs.actvar[i]]
	end

	------------------------------------------------------------------------
	-- check a limit, string m provided as an error message
	------------------------------------------------------------------------
	function luaY:checklimit(fs, v, l, m)
		if v > l then
			self:errorlimit(fs, l, m)
		end
	end

	--[[--------------------------------------------------------------------
-- nodes for block list (list of active blocks)
-- struct BlockCnt:
--   previous  -- chain (table: BlockCnt)
--   breaklist  -- list of jumps out of this loop
--   nactvar  -- # active local variables outside the breakable structure
--   upval  -- true if some variable in the block is an upvalue (boolean)
--   isbreakable  -- true if 'block' is a loop (boolean)
----------------------------------------------------------------------]]

	------------------------------------------------------------------------
	-- prototypes for recursive non-terminal functions
	------------------------------------------------------------------------
	-- prototypes deleted; not required in Lua

	------------------------------------------------------------------------
	-- reanchor if last token is has a constant string, see close_func()
	-- * used only in close_func()
	------------------------------------------------------------------------
	function luaY:anchor_token(ls)
		if ls.t.token == "TK_NAME" or ls.t.token == "TK_STRING" then
			-- not relevant to Lua implementation of parser
			-- local ts = ls.t.seminfo
			-- luaX_newstring(ls, getstr(ts), ts->tsv.len); /* C */
		end
	end

	------------------------------------------------------------------------
	-- throws a syntax error if token expected is not there
	------------------------------------------------------------------------
	function luaY:error_expected(ls, token)
		luaX:syntaxerror(ls, string.format(self.LUA_QS .. " expected", luaX:token2str(ls, token)))
	end

	------------------------------------------------------------------------
	-- prepares error message for display, for limits exceeded
	-- * used only in checklimit()
	------------------------------------------------------------------------
	function luaY:errorlimit(fs, limit, what)
		local msg = (fs.f.lineDefined == 0) and string.format("main function has more than %d %s", limit, what)
			or string.format("function at line %d has more than %d %s", fs.f.lineDefined, limit, what)
		luaX:lexerror(fs.ls, msg, 0)
	end

	------------------------------------------------------------------------
	-- tests for a token, returns outcome
	-- * return value changed to boolean
	------------------------------------------------------------------------
	function luaY:testnext(ls, c)
		if ls.t.token == c then
			luaX:next(ls)
			return true
		else
			return false
		end
	end

	------------------------------------------------------------------------
	-- check for existence of a token, throws error if not found
	------------------------------------------------------------------------
	function luaY:check(ls, c)
		if ls.t.token ~= c then
			self:error_expected(ls, c)
		end
	end

	------------------------------------------------------------------------
	-- verify existence of a token, then skip it
	------------------------------------------------------------------------
	function luaY:checknext(ls, c)
		self:check(ls, c)
		luaX:next(ls)
	end

	------------------------------------------------------------------------
	-- throws error if condition not matched
	------------------------------------------------------------------------
	function luaY:check_condition(ls, c, msg)
		if not c then
			luaX:syntaxerror(ls, msg)
		end
	end

	------------------------------------------------------------------------
	-- verifies token conditions are met or else throw error
	------------------------------------------------------------------------
	function luaY:check_match(ls, what, who, where)
		if not self:testnext(ls, what) then
			if where == ls.linenumber then
				self:error_expected(ls, what)
			else
				luaX:syntaxerror(
					ls,
					string.format(
						self.LUA_QS .. " expected (to close " .. self.LUA_QS .. " at line %d)",
						luaX:token2str(ls, what),
						luaX:token2str(ls, who),
						where
					)
				)
			end
		end
	end

	------------------------------------------------------------------------
	-- expect that token is a name, return the name
	------------------------------------------------------------------------
	function luaY:str_checkname(ls)
		self:check(ls, "TK_NAME")
		local ts = ls.t.seminfo
		luaX:next(ls)
		return ts
	end

	------------------------------------------------------------------------
	-- initialize a struct expdesc, expression description data structure
	------------------------------------------------------------------------
	function luaY:init_exp(e, k, i)
		e.f, e.t = luaK.NO_JUMP, luaK.NO_JUMP
		e.k = k
		e.info = i
	end

	------------------------------------------------------------------------
	-- adds given string s in string pool, sets e as VK
	------------------------------------------------------------------------
	function luaY:codestring(ls, e, s)
		self:init_exp(e, "VK", luaK:stringK(ls.fs, s))
	end

	------------------------------------------------------------------------
	-- consume a name token, adds it to string pool, sets e as VK
	------------------------------------------------------------------------
	function luaY:checkname(ls, e)
		self:codestring(ls, e, self:str_checkname(ls))
	end

	------------------------------------------------------------------------
	-- creates struct entry for a local variable
	-- * used only in new_localvar()
	------------------------------------------------------------------------
	function luaY:registerlocalvar(ls, varname)
		local fs = ls.fs
		local f = fs.f
		self:growvector(ls.L, f.locvars, fs.nlocvars, f.sizelocvars, nil, self.SHRT_MAX, "too many local variables")
		-- loop to initialize empty f.locvar positions not required
		f.locvars[fs.nlocvars] = {} -- LocVar
		f.locvars[fs.nlocvars].varname = varname
		-- luaC_objbarrier(ls.L, f, varname) /* GC */
		local nlocvars = fs.nlocvars
		fs.nlocvars = fs.nlocvars + 1
		return nlocvars
	end

	------------------------------------------------------------------------
	-- creates a new local variable given a name and an offset from nactvar
	-- * used in fornum(), forlist(), parlist(), body()
	------------------------------------------------------------------------
	function luaY:new_localvarliteral(ls, v, n)
		self:new_localvar(ls, v, n)
	end

	------------------------------------------------------------------------
	-- register a local variable, set in active variable list
	------------------------------------------------------------------------
	function luaY:new_localvar(ls, name, n)
		local fs = ls.fs
		self:checklimit(fs, fs.nactvar + n + 1, self.LUAI_MAXVARS, "local variables")
		fs.actvar[fs.nactvar + n] = self:registerlocalvar(ls, name)
	end

	------------------------------------------------------------------------
	-- adds nvars number of new local variables, set debug information
	------------------------------------------------------------------------
	function luaY:adjustlocalvars(ls, nvars)
		local fs = ls.fs
		fs.nactvar = fs.nactvar + nvars
		for i = nvars, 1, -1 do
			self:getlocvar(fs, fs.nactvar - i).startpc = fs.pc
		end
	end

	------------------------------------------------------------------------
	-- removes a number of locals, set debug information
	------------------------------------------------------------------------
	function luaY:removevars(ls, tolevel)
		local fs = ls.fs
		while fs.nactvar > tolevel do
			fs.nactvar = fs.nactvar - 1
			self:getlocvar(fs, fs.nactvar).endpc = fs.pc
		end
	end

	------------------------------------------------------------------------
	-- returns an existing upvalue index based on the given name, or
	-- creates a new upvalue struct entry and returns the new index
	-- * used only in singlevaraux()
	------------------------------------------------------------------------
	function luaY:indexupvalue(fs, name, v)
		local f = fs.f
		for i = 0, f.nups - 1 do
			if fs.upvalues[i].k == v.k and fs.upvalues[i].info == v.info then
				assert(f.upvalues[i] == name)
				return i
			end
		end
		-- new one
		self:checklimit(fs, f.nups + 1, self.LUAI_MAXUPVALUES, "upvalues")
		self:growvector(fs.L, f.upvalues, f.nups, f.sizeupvalues, nil, self.MAX_INT, "")
		-- loop to initialize empty f.upvalues positions not required
		f.upvalues[f.nups] = name
		-- luaC_objbarrier(fs->L, f, name); /* GC */
		assert(v.k == "VLOCAL" or v.k == "VUPVAL")
		-- this is a partial copy; only k & info fields used
		fs.upvalues[f.nups] = { k = v.k, info = v.info }
		local nups = f.nups
		f.nups = f.nups + 1
		return nups
	end

	------------------------------------------------------------------------
	-- search the local variable namespace of the given fs for a match
	-- * used only in singlevaraux()
	------------------------------------------------------------------------
	function luaY:searchvar(fs, n)
		for i = fs.nactvar - 1, 0, -1 do
			if n == self:getlocvar(fs, i).varname then
				return i
			end
		end
		return -1 -- not found
	end

	------------------------------------------------------------------------
	-- * mark upvalue flags in function states up to a given level
	-- * used only in singlevaraux()
	------------------------------------------------------------------------
	function luaY:markupval(fs, level)
		local bl = fs.bl
		while bl and bl.nactvar > level do
			bl = bl.previous
		end
		if bl then
			bl.upval = true
		end
	end

	------------------------------------------------------------------------
	-- handle locals, globals and upvalues and related processing
	-- * search mechanism is recursive, calls itself to search parents
	-- * used only in singlevar()
	------------------------------------------------------------------------
	function luaY:singlevaraux(fs, n, var, base)
		if fs == nil then -- no more levels?
			self:init_exp(var, "VGLOBAL", luaP.NO_REG) -- default is global variable
			return "VGLOBAL"
		else
			local v = self:searchvar(fs, n) -- look up at current level
			if v >= 0 then
				self:init_exp(var, "VLOCAL", v)
				if base == 0 then
					self:markupval(fs, v) -- local will be used as an upval
				end
				return "VLOCAL"
			else -- not found at current level; try upper one
				if self:singlevaraux(fs.prev, n, var, 0) == "VGLOBAL" then
					return "VGLOBAL"
				end
				var.info = self:indexupvalue(fs, n, var) -- else was LOCAL or UPVAL
				var.k = "VUPVAL" -- upvalue in this level
				return "VUPVAL"
			end --if v
		end --if fs
	end

	------------------------------------------------------------------------
	-- consume a name token, creates a variable (global|local|upvalue)
	-- * used in prefixexp(), funcname()
	------------------------------------------------------------------------
	function luaY:singlevar(ls, var)
		local varname = self:str_checkname(ls)
		local fs = ls.fs
		if self:singlevaraux(fs, varname, var, 1) == "VGLOBAL" then
			var.info = luaK:stringK(fs, varname) -- info points to global name
		end
	end

	------------------------------------------------------------------------
	-- adjust RHS to match LHS in an assignment
	-- * used in assignment(), forlist(), localstat()
	------------------------------------------------------------------------
	function luaY:adjust_assign(ls, nvars, nexps, e)
		local fs = ls.fs
		local extra = nvars - nexps
		if self:hasmultret(e.k) then
			extra = extra + 1 -- includes call itself
			if extra <= 0 then
				extra = 0
			end
			luaK:setreturns(fs, e, extra) -- last exp. provides the difference
			if extra > 1 then
				luaK:reserveregs(fs, extra - 1)
			end
		else
			if e.k ~= "VVOID" then
				luaK:exp2nextreg(fs, e)
			end -- close last expression
			if extra > 0 then
				local reg = fs.freereg
				luaK:reserveregs(fs, extra)
				luaK:_nil(fs, reg, extra)
			end
		end
	end

	------------------------------------------------------------------------
	-- tracks and limits parsing depth, assert check at end of parsing
	------------------------------------------------------------------------
	function luaY:enterlevel(ls)
		ls.L.nCcalls = ls.L.nCcalls + 1
		if ls.L.nCcalls > self.LUAI_MAXCCALLS then
			luaX:lexerror(ls, "chunk has too many syntax levels", 0)
		end
	end

	------------------------------------------------------------------------
	-- tracks parsing depth, a pair with luaY:enterlevel()
	------------------------------------------------------------------------
	function luaY:leavelevel(ls)
		ls.L.nCcalls = ls.L.nCcalls - 1
	end

	------------------------------------------------------------------------
	-- enters a code unit, initializes elements
	------------------------------------------------------------------------
	function luaY:enterblock(fs, bl, isbreakable)
		bl.breaklist = luaK.NO_JUMP
		bl.isbreakable = isbreakable
		bl.nactvar = fs.nactvar
		bl.upval = false
		bl.previous = fs.bl
		fs.bl = bl
		assert(fs.freereg == fs.nactvar)
	end

	------------------------------------------------------------------------
	-- leaves a code unit, close any upvalues
	------------------------------------------------------------------------
	function luaY:leaveblock(fs)
		local bl = fs.bl
		fs.bl = bl.previous
		self:removevars(fs.ls, bl.nactvar)
		if bl.upval then
			luaK:codeABC(fs, "OP_CLOSE", bl.nactvar, 0, 0)
		end
		-- a block either controls scope or breaks (never both)
		assert(not bl.isbreakable or not bl.upval)
		assert(bl.nactvar == fs.nactvar)
		fs.freereg = fs.nactvar -- free registers
		luaK:patchtohere(fs, bl.breaklist)
	end

	------------------------------------------------------------------------
	-- implement the instantiation of a function prototype, append list of
	-- upvalues after the instantiation instruction
	-- * used only in body()
	------------------------------------------------------------------------
	function luaY:pushclosure(ls, func, v)
		local fs = ls.fs
		local f = fs.f
		self:growvector(ls.L, f.p, fs.np, f.sizep, nil, luaP.MAXARG_Bx, "constant table overflow")
		-- loop to initialize empty f.p positions not required
		f.p[fs.np] = func.f
		fs.np = fs.np + 1
		-- luaC_objbarrier(ls->L, f, func->f); /* C */
		self:init_exp(v, "VRELOCABLE", luaK:codeABx(fs, "OP_CLOSURE", 0, fs.np - 1))
		for i = 0, func.f.nups - 1 do
			local o = (func.upvalues[i].k == "VLOCAL") and "OP_MOVE" or "OP_GETUPVAL"
			luaK:codeABC(fs, o, 0, func.upvalues[i].info, 0)
		end
	end

	------------------------------------------------------------------------
	-- opening of a function
	------------------------------------------------------------------------
	function luaY:open_func(ls, fs)
		local L = ls.L
		local f = self:newproto(ls.L)
		fs.f = f
		fs.prev = ls.fs -- linked list of funcstates
		fs.ls = ls
		fs.L = L
		ls.fs = fs
		fs.pc = 0
		fs.lasttarget = -1
		fs.jpc = luaK.NO_JUMP
		fs.freereg = 0
		fs.nk = 0
		fs.np = 0
		fs.nlocvars = 0
		fs.nactvar = 0
		fs.bl = nil
		f.source = ls.source
		f.maxstacksize = 2 -- registers 0/1 are always valid
		fs.h = {} -- constant table; was luaH_new call
		-- anchor table of constants and prototype (to avoid being collected)
		-- sethvalue2s(L, L->top, fs->h); incr_top(L); /* C */
		-- setptvalue2s(L, L->top, f); incr_top(L);
	end

	------------------------------------------------------------------------
	-- closing of a function
	------------------------------------------------------------------------
	function luaY:close_func(ls)
		local L = ls.L
		local fs = ls.fs
		local f = fs.f
		self:removevars(ls, 0)
		luaK:ret(fs, 0, 0) -- final return
		-- luaM_reallocvector deleted for f->code, f->lineinfo, f->k, f->p,
		-- f->locvars, f->upvalues; not required for Lua table arrays
		f.sizecode = fs.pc
		f.sizelineinfo = fs.pc
		f.sizek = fs.nk
		f.sizep = fs.np
		f.sizelocvars = fs.nlocvars
		f.sizeupvalues = f.nups
		--assert(luaG_checkcode(f))  -- currently not implemented
		assert(fs.bl == nil)
		ls.fs = fs.prev
		-- the following is not required for this implementation; kept here
		-- for completeness
		-- L->top -= 2;  /* remove table and prototype from the stack */
		-- last token read was anchored in defunct function; must reanchor it
		if fs then
			self:anchor_token(ls)
		end
	end

	------------------------------------------------------------------------
	-- parser initialization function
	-- * note additional sub-tables needed for LexState, FuncState
	------------------------------------------------------------------------
	function luaY:parser(L, z, buff, name)
		local lexstate = {} -- LexState
		lexstate.t = {}
		lexstate.lookahead = {}
		local funcstate = {} -- FuncState
		funcstate.upvalues = {}
		funcstate.actvar = {}
		-- the following nCcalls initialization added for convenience
		L.nCcalls = 0
		lexstate.buff = buff
		luaX:setinput(L, lexstate, z, name)
		self:open_func(lexstate, funcstate)
		funcstate.f.is_vararg = self.VARARG_ISVARARG -- main func. is always vararg
		luaX:next(lexstate) -- read first token
		self:chunk(lexstate)
		self:check(lexstate, "TK_EOS")
		self:close_func(lexstate)
		assert(funcstate.prev == nil)
		assert(funcstate.f.nups == 0)
		assert(lexstate.fs == nil)
		return funcstate.f
	end

	--[[--------------------------------------------------------------------
-- GRAMMAR RULES
----------------------------------------------------------------------]]

	------------------------------------------------------------------------
	-- parse a function name suffix, for function call specifications
	-- * used in primaryexp(), funcname()
	------------------------------------------------------------------------
	function luaY:field(ls, v)
		-- field -> ['.' | ':'] NAME
		local fs = ls.fs
		local key = {} -- expdesc
		luaK:exp2anyreg(fs, v)
		luaX:next(ls) -- skip the dot or colon
		self:checkname(ls, key)
		luaK:indexed(fs, v, key)
	end

	------------------------------------------------------------------------
	-- parse a table indexing suffix, for constructors, expressions
	-- * used in recfield(), primaryexp()
	------------------------------------------------------------------------
	function luaY:yindex(ls, v)
		-- index -> '[' expr ']'
		luaX:next(ls) -- skip the '['
		self:expr(ls, v)
		luaK:exp2val(ls.fs, v)
		self:checknext(ls, "]")
	end

	--[[--------------------------------------------------------------------
-- Rules for Constructors
----------------------------------------------------------------------]]

	--[[--------------------------------------------------------------------
-- struct ConsControl:
--   v  -- last list item read (table: struct expdesc)
--   t  -- table descriptor (table: struct expdesc)
--   nh  -- total number of 'record' elements
--   na  -- total number of array elements
--   tostore  -- number of array elements pending to be stored
----------------------------------------------------------------------]]

	------------------------------------------------------------------------
	-- parse a table record (hash) field
	-- * used in constructor()
	------------------------------------------------------------------------
	function luaY:recfield(ls, cc)
		-- recfield -> (NAME | '['exp1']') = exp1
		local fs = ls.fs
		local reg = ls.fs.freereg
		local key, val = {}, {} -- expdesc
		if ls.t.token == "TK_NAME" then
			self:checklimit(fs, cc.nh, self.MAX_INT, "items in a constructor")
			self:checkname(ls, key)
		else -- ls->t.token == '['
			self:yindex(ls, key)
		end
		cc.nh = cc.nh + 1
		self:checknext(ls, "=")
		local rkkey = luaK:exp2RK(fs, key)
		self:expr(ls, val)
		luaK:codeABC(fs, "OP_SETTABLE", cc.t.info, rkkey, luaK:exp2RK(fs, val))
		fs.freereg = reg -- free registers
	end

	------------------------------------------------------------------------
	-- emit a set list instruction if enough elements (LFIELDS_PER_FLUSH)
	-- * used in constructor()
	------------------------------------------------------------------------
	function luaY:closelistfield(fs, cc)
		if cc.v.k == "VVOID" then
			return
		end -- there is no list item
		luaK:exp2nextreg(fs, cc.v)
		cc.v.k = "VVOID"
		if cc.tostore == luaP.LFIELDS_PER_FLUSH then
			luaK:setlist(fs, cc.t.info, cc.na, cc.tostore) -- flush
			cc.tostore = 0 -- no more items pending
		end
	end

	------------------------------------------------------------------------
	-- emit a set list instruction at the end of parsing list constructor
	-- * used in constructor()
	------------------------------------------------------------------------
	function luaY:lastlistfield(fs, cc)
		if cc.tostore == 0 then
			return
		end
		if self:hasmultret(cc.v.k) then
			luaK:setmultret(fs, cc.v)
			luaK:setlist(fs, cc.t.info, cc.na, self.LUA_MULTRET)
			cc.na = cc.na - 1 -- do not count last expression (unknown number of elements)
		else
			if cc.v.k ~= "VVOID" then
				luaK:exp2nextreg(fs, cc.v)
			end
			luaK:setlist(fs, cc.t.info, cc.na, cc.tostore)
		end
	end

	------------------------------------------------------------------------
	-- parse a table list (array) field
	-- * used in constructor()
	------------------------------------------------------------------------
	function luaY:listfield(ls, cc)
		self:expr(ls, cc.v)
		self:checklimit(ls.fs, cc.na, self.MAX_INT, "items in a constructor")
		cc.na = cc.na + 1
		cc.tostore = cc.tostore + 1
	end

	------------------------------------------------------------------------
	-- parse a table constructor
	-- * used in funcargs(), simpleexp()
	------------------------------------------------------------------------
	function luaY:constructor(ls, t)
		-- constructor -> '{' [ field { fieldsep field } [ fieldsep ] ] '}'
		-- field -> recfield | listfield
		-- fieldsep -> ',' | ';'
		local fs = ls.fs
		local line = ls.linenumber
		local pc = luaK:codeABC(fs, "OP_NEWTABLE", 0, 0, 0)
		local cc = {} -- ConsControl
		cc.v = {}
		cc.na, cc.nh, cc.tostore = 0, 0, 0
		cc.t = t
		self:init_exp(t, "VRELOCABLE", pc)
		self:init_exp(cc.v, "VVOID", 0) -- no value (yet)
		luaK:exp2nextreg(ls.fs, t) -- fix it at stack top (for gc)
		self:checknext(ls, "{")
		repeat
			assert(cc.v.k == "VVOID" or cc.tostore > 0)
			if ls.t.token == "}" then
				break
			end
			self:closelistfield(fs, cc)
			local c = ls.t.token

			if c == "TK_NAME" then -- may be listfields or recfields
				luaX:lookahead(ls)
				if ls.lookahead.token ~= "=" then -- expression?
					self:listfield(ls, cc)
				else
					self:recfield(ls, cc)
				end
			elseif c == "[" then -- constructor_item -> recfield
				self:recfield(ls, cc)
			else -- constructor_part -> listfield
				self:listfield(ls, cc)
			end
		until not self:testnext(ls, ",") and not self:testnext(ls, ";")
		self:check_match(ls, "}", "{", line)
		self:lastlistfield(fs, cc)
		luaP:SETARG_B(fs.f.code[pc], self:int2fb(cc.na)) -- set initial array size
		luaP:SETARG_C(fs.f.code[pc], self:int2fb(cc.nh)) -- set initial table size
	end

	-- }======================================================================

	------------------------------------------------------------------------
	-- parse the arguments (parameters) of a function declaration
	-- * used in body()
	------------------------------------------------------------------------
	function luaY:parlist(ls)
		-- parlist -> [ param { ',' param } ]
		local fs = ls.fs
		local f = fs.f
		local nparams = 0
		f.is_vararg = 0
		if ls.t.token ~= ")" then -- is 'parlist' not empty?
			repeat
				local c = ls.t.token
				if c == "TK_NAME" then -- param -> NAME
					self:new_localvar(ls, self:str_checkname(ls), nparams)
					nparams = nparams + 1
				elseif c == "TK_DOTS" then -- param -> `...'
					luaX:next(ls)
					-- [[
					-- #if defined(LUA_COMPAT_VARARG)
					-- use `arg' as default name
					self:new_localvarliteral(ls, "arg", nparams)
					nparams = nparams + 1
					f.is_vararg = self.VARARG_HASARG + self.VARARG_NEEDSARG
					-- #endif
					--]]
					f.is_vararg = f.is_vararg + self.VARARG_ISVARARG
				else
					luaX:syntaxerror(ls, "<name> or " .. self:LUA_QL("...") .. " expected")
				end
			until f.is_vararg ~= 0 or not self:testnext(ls, ",")
		end --if
		self:adjustlocalvars(ls, nparams)
		-- NOTE: the following works only when HASARG_MASK is 2!
		f.numparams = fs.nactvar - (f.is_vararg % self.HASARG_MASK)
		luaK:reserveregs(fs, fs.nactvar) -- reserve register for parameters
	end

	------------------------------------------------------------------------
	-- parse function declaration body
	-- * used in simpleexp(), localfunc(), funcstat()
	------------------------------------------------------------------------
	function luaY:body(ls, e, needself, line)
		-- body ->  '(' parlist ')' chunk END
		local new_fs = {} -- FuncState
		new_fs.upvalues = {}
		new_fs.actvar = {}
		self:open_func(ls, new_fs)
		new_fs.f.lineDefined = line
		self:checknext(ls, "(")
		if needself then
			self:new_localvarliteral(ls, "self", 0)
			self:adjustlocalvars(ls, 1)
		end
		self:parlist(ls)
		self:checknext(ls, ")")
		self:chunk(ls)
		new_fs.f.lastlinedefined = ls.linenumber
		self:check_match(ls, "TK_END", "TK_FUNCTION", line)
		self:close_func(ls)
		self:pushclosure(ls, new_fs, e)
	end

	------------------------------------------------------------------------
	-- parse a list of comma-separated expressions
	-- * used is multiple locations
	------------------------------------------------------------------------
	function luaY:explist1(ls, v)
		-- explist1 -> expr { ',' expr }
		local n = 1 -- at least one expression
		self:expr(ls, v)
		while self:testnext(ls, ",") do
			luaK:exp2nextreg(ls.fs, v)
			self:expr(ls, v)
			n = n + 1
		end
		return n
	end

	------------------------------------------------------------------------
	-- parse the parameters of a function call
	-- * contrast with parlist(), used in function declarations
	-- * used in primaryexp()
	------------------------------------------------------------------------
	function luaY:funcargs(ls, f)
		local fs = ls.fs
		local args = {} -- expdesc
		local nparams
		local line = ls.linenumber
		local c = ls.t.token
		if c == "(" then -- funcargs -> '(' [ explist1 ] ')'
			if line ~= ls.lastline then
				luaX:syntaxerror(ls, "ambiguous syntax (function call x new statement)")
			end
			luaX:next(ls)
			if ls.t.token == ")" then -- arg list is empty?
				args.k = "VVOID"
			else
				self:explist1(ls, args)
				luaK:setmultret(fs, args)
			end
			self:check_match(ls, ")", "(", line)
		elseif c == "{" then -- funcargs -> constructor
			self:constructor(ls, args)
		elseif c == "TK_STRING" then -- funcargs -> STRING
			self:codestring(ls, args, ls.t.seminfo)
			luaX:next(ls) -- must use 'seminfo' before 'next'
		else
			luaX:syntaxerror(ls, "function arguments expected")
			return
		end
		assert(f.k == "VNONRELOC")
		local base = f.info -- base register for call
		if self:hasmultret(args.k) then
			nparams = self.LUA_MULTRET -- open call
		else
			if args.k ~= "VVOID" then
				luaK:exp2nextreg(fs, args) -- close last argument
			end
			nparams = fs.freereg - (base + 1)
		end
		self:init_exp(f, "VCALL", luaK:codeABC(fs, "OP_CALL", base, nparams + 1, 2))
		luaK:fixline(fs, line)
		fs.freereg = base + 1 -- call remove function and arguments and leaves
		-- (unless changed) one result
	end

	--[[--------------------------------------------------------------------
-- Expression parsing
----------------------------------------------------------------------]]

	------------------------------------------------------------------------
	-- parses an expression in parentheses or a single variable
	-- * used in primaryexp()
	------------------------------------------------------------------------
	function luaY:prefixexp(ls, v)
		-- prefixexp -> NAME | '(' expr ')'
		local c = ls.t.token
		if c == "(" then
			local line = ls.linenumber
			luaX:next(ls)
			self:expr(ls, v)
			self:check_match(ls, ")", "(", line)
			luaK:dischargevars(ls.fs, v)
		elseif c == "TK_NAME" then
			self:singlevar(ls, v)
		else
			luaX:syntaxerror(ls, "unexpected symbol")
		end --if c
		return
	end

	------------------------------------------------------------------------
	-- parses a prefixexp (an expression in parentheses or a single variable)
	-- or a function call specification
	-- * used in simpleexp(), assignment(), exprstat()
	------------------------------------------------------------------------
	function luaY:primaryexp(ls, v)
		-- primaryexp ->
		--    prefixexp { '.' NAME | '[' exp ']' | ':' NAME funcargs | funcargs }
		local fs = ls.fs
		self:prefixexp(ls, v)
		while true do
			local c = ls.t.token
			if c == "." then -- field
				self:field(ls, v)
			elseif c == "[" then -- '[' exp1 ']'
				local key = {} -- expdesc
				luaK:exp2anyreg(fs, v)
				self:yindex(ls, key)
				luaK:indexed(fs, v, key)
			elseif c == ":" then -- ':' NAME funcargs
				local key = {} -- expdesc
				luaX:next(ls)
				self:checkname(ls, key)
				luaK:_self(fs, v, key)
				self:funcargs(ls, v)
			elseif c == "(" or c == "TK_STRING" or c == "{" then -- funcargs
				luaK:exp2nextreg(fs, v)
				self:funcargs(ls, v)
			else
				return
			end --if c
		end --while
	end

	------------------------------------------------------------------------
	-- parses general expression types, constants handled here
	-- * used in subexpr()
	------------------------------------------------------------------------
	function luaY:simpleexp(ls, v)
		-- simpleexp -> NUMBER | STRING | NIL | TRUE | FALSE | ... |
		--              constructor | FUNCTION body | primaryexp
		local c = ls.t.token
		if c == "TK_NUMBER" then
			self:init_exp(v, "VKNUM", 0)
			v.nval = ls.t.seminfo
		elseif c == "TK_STRING" then
			self:codestring(ls, v, ls.t.seminfo)
		elseif c == "TK_NIL" then
			self:init_exp(v, "VNIL", 0)
		elseif c == "TK_TRUE" then
			self:init_exp(v, "VTRUE", 0)
		elseif c == "TK_FALSE" then
			self:init_exp(v, "VFALSE", 0)
		elseif c == "TK_DOTS" then -- vararg
			local fs = ls.fs
			self:check_condition(
				ls,
				fs.f.is_vararg ~= 0,
				"cannot use " .. self:LUA_QL("...") .. " outside a vararg function"
			)
			-- NOTE: the following substitutes for a bitop, but is value-specific
			local is_vararg = fs.f.is_vararg
			if is_vararg >= self.VARARG_NEEDSARG then
				fs.f.is_vararg = is_vararg - self.VARARG_NEEDSARG -- don't need 'arg'
			end
			self:init_exp(v, "VVARARG", luaK:codeABC(fs, "OP_VARARG", 0, 1, 0))
		elseif c == "{" then -- constructor
			self:constructor(ls, v)
			return
		elseif c == "TK_FUNCTION" then
			luaX:next(ls)
			self:body(ls, v, false, ls.linenumber)
			return
		else
			self:primaryexp(ls, v)
			return
		end --if c
		luaX:next(ls)
	end

	------------------------------------------------------------------------
	-- Translates unary operators tokens if found, otherwise returns
	-- OPR_NOUNOPR. getunopr() and getbinopr() are used in subexpr().
	-- * used in subexpr()
	------------------------------------------------------------------------
	function luaY:getunopr(op)
		if op == "TK_NOT" then
			return "OPR_NOT"
		elseif op == "-" then
			return "OPR_MINUS"
		elseif op == "#" then
			return "OPR_LEN"
		else
			return "OPR_NOUNOPR"
		end
	end

	------------------------------------------------------------------------
	-- Translates binary operator tokens if found, otherwise returns
	-- OPR_NOBINOPR. Code generation uses OPR_* style tokens.
	-- * used in subexpr()
	------------------------------------------------------------------------
	luaY.getbinopr_table = {
		["+"] = "OPR_ADD",
		["-"] = "OPR_SUB",
		["*"] = "OPR_MUL",
		["/"] = "OPR_DIV",
		["%"] = "OPR_MOD",
		["^"] = "OPR_POW",
		["TK_CONCAT"] = "OPR_CONCAT",
		["TK_NE"] = "OPR_NE",
		["TK_EQ"] = "OPR_EQ",
		["<"] = "OPR_LT",
		["TK_LE"] = "OPR_LE",
		[">"] = "OPR_GT",
		["TK_GE"] = "OPR_GE",
		["TK_AND"] = "OPR_AND",
		["TK_OR"] = "OPR_OR",
	}
	function luaY:getbinopr(op)
		local opr = self.getbinopr_table[op]
		if opr then
			return opr
		else
			return "OPR_NOBINOPR"
		end
	end

	------------------------------------------------------------------------
	-- // Luau compound operator translation
	-- Also the concat operator is an odd one out, concatting uses a different type of operation
	-- because concatting concats a range of operators, I guess its an optimisation or something
	-- ccuser44 added this array, but never actually implemented it (?), so moo1210 did.
	------------------------------------------------------------------------
	luaY.COMPOUND_OP_TRANSLATE = {
		TK_ASSIGN_ADD = "OP_ADD",
		TK_ASSIGN_SUB = "OP_SUB",
		TK_ASSIGN_MUL = "OP_MUL",
		TK_ASSIGN_DIV = "OP_DIV",
		TK_ASSIGN_MOD = "OP_MOD",
		TK_ASSIGN_POW = "OP_POW",
	}
	function luaY:getcompopr(op)
		local opr = self.COMPOUND_OP_TRANSLATE[op]
		if opr then
			return opr
		else
			return "OP_NOCOMOPR"
		end
	end

	------------------------------------------------------------------------
	-- the following priority table consists of pairs of left/right values
	-- for binary operators (was a static const struct); grep for ORDER OPR
	-- * the following struct is replaced:
	--   static const struct {
	--     lu_byte left;  /* left priority for each binary operator */
	--     lu_byte right; /* right priority */
	--   } priority[] = {  /* ORDER OPR */
	------------------------------------------------------------------------
	luaY.priority = {
		{ 6, 6 },
		{ 6, 6 },
		{ 7, 7 },
		{ 7, 7 },
		{ 7, 7 }, -- `+' `-' `/' `%'
		{ 10, 9 },
		{ 5, 4 }, -- power and concat (right associative)
		{ 3, 3 },
		{ 3, 3 }, -- equality
		{ 3, 3 },
		{ 3, 3 },
		{ 3, 3 },
		{ 3, 3 }, -- order
		{ 2, 2 },
		{ 1, 1 }, -- logical (and/or)
	}

	luaY.UNARY_PRIORITY = 8 -- priority for unary operators

	------------------------------------------------------------------------
	-- Parse subexpressions. Includes handling of unary operators and binary
	-- operators. A subexpr is given the rhs priority level of the operator
	-- immediately left of it, if any (limit is -1 if none,) and if a binop
	-- is found, limit is compared with the lhs priority level of the binop
	-- in order to determine which executes first.
	------------------------------------------------------------------------

	------------------------------------------------------------------------
	-- subexpr -> (simpleexp | unop subexpr) { binop subexpr }
	-- where 'binop' is any binary operator with a priority higher than 'limit'
	-- * for priority lookups with self.priority[], 1=left and 2=right
	-- * recursively called
	-- * used in expr()
	------------------------------------------------------------------------
	function luaY:subexpr(ls, v, limit)
		self:enterlevel(ls)
		local uop = self:getunopr(ls.t.token)
		if uop ~= "OPR_NOUNOPR" then
			luaX:next(ls)
			self:subexpr(ls, v, self.UNARY_PRIORITY)
			luaK:prefix(ls.fs, uop, v)
		else
			self:simpleexp(ls, v)
		end
		-- expand while operators have priorities higher than 'limit'
		local op = self:getbinopr(ls.t.token)
		while op ~= "OPR_NOBINOPR" and self.priority[luaK.BinOpr[op] + 1][1] > limit do
			local v2 = {} -- expdesc
			luaX:next(ls)
			luaK:infix(ls.fs, op, v)
			-- read sub-expression with higher priority
			local nextop = self:subexpr(ls, v2, self.priority[luaK.BinOpr[op] + 1][2])
			luaK:posfix(ls.fs, op, v, v2)
			op = nextop
		end
		self:leavelevel(ls)
		return op -- return first untreated operator
	end

	------------------------------------------------------------------------
	-- Expression parsing starts here. Function subexpr is entered with the
	-- left operator (which is non-existent) priority of -1, which is lower
	-- than all actual operators. Expr information is returned in parm v.
	-- * used in multiple locations
	------------------------------------------------------------------------
	function luaY:expr(ls, v)
		self:subexpr(ls, v, 0)
	end

	-- }====================================================================

	--[[--------------------------------------------------------------------
-- Rules for Statements
----------------------------------------------------------------------]]

	------------------------------------------------------------------------
	-- checks next token, used as a look-ahead
	-- * returns boolean instead of 0|1
	-- * used in retstat(), chunk()
	------------------------------------------------------------------------
	function luaY:block_follow(token)
		if
			token == "TK_ELSE"
			or token == "TK_ELSEIF"
			or token == "TK_END"
			or token == "TK_UNTIL"
			or token == "TK_EOS"
		then
			return true
		else
			return false
		end
	end

	------------------------------------------------------------------------
	-- parse a code block or unit
	-- * used in multiple functions
	------------------------------------------------------------------------
	function luaY:block(ls)
		-- block -> chunk
		local fs = ls.fs
		local bl = {} -- BlockCnt
		self:enterblock(fs, bl, false)
		self:chunk(ls)
		assert(bl.breaklist == luaK.NO_JUMP)
		self:leaveblock(fs)
	end

	------------------------------------------------------------------------
	-- structure to chain all variables in the left-hand side of an
	-- assignment
	-- struct LHS_assign:
	--   prev  -- (table: struct LHS_assign)
	--   v  -- variable (global, local, upvalue, or indexed) (table: expdesc)
	------------------------------------------------------------------------

	------------------------------------------------------------------------
	-- check whether, in an assignment to a local variable, the local variable
	-- is needed in a previous assignment (to a table). If so, save original
	-- local value in a safe place and use this safe copy in the previous
	-- assignment.
	-- * used in assignment()
	------------------------------------------------------------------------
	function luaY:check_conflict(ls, lh, v)
		local fs = ls.fs
		local extra = fs.freereg -- eventual position to save local variable
		local conflict = false
		while lh do
			if lh.v.k == "VINDEXED" then
				if lh.v.info == v.info then -- conflict?
					conflict = true
					lh.v.info = extra -- previous assignment will use safe copy
				end
				if lh.v.aux == v.info then -- conflict?
					conflict = true
					lh.v.aux = extra -- previous assignment will use safe copy
				end
			end
			lh = lh.prev
		end
		if conflict then
			luaK:codeABC(fs, "OP_MOVE", fs.freereg, v.info, 0) -- make copy
			luaK:reserveregs(fs, 1)
		end
	end

	------------------------------------------------------------------------
	-- parse a variable assignment sequence
	-- * recursively called
	-- * used in exprstat()
	------------------------------------------------------------------------
	function luaY:assignment(ls, lh, nvars)
		local e = {} -- expdesc
		-- test was: VLOCAL <= lh->v.k && lh->v.k <= VINDEXED
		local c = lh.v.k
		self:check_condition(ls, c == "VLOCAL" or c == "VUPVAL" or c == "VGLOBAL" or c == "VINDEXED", "syntax error")
		if self:testnext(ls, ",") then -- assignment -> ',' primaryexp assignment
			local nv = {} -- LHS_assign
			nv.v = {}
			nv.prev = lh
			self:primaryexp(ls, nv.v)
			if nv.v.k == "VLOCAL" then
				self:check_conflict(ls, lh, nv.v)
			end
			self:checklimit(ls.fs, nvars, self.LUAI_MAXCCALLS - ls.L.nCcalls, "variables in assignment")
			self:assignment(ls, nv, nvars + 1)
		else -- assignment -> '=' explist1
			local compOpr = self:getcompopr(ls.t.token)
			if compOpr ~= "OP_NOCOMOPR" then
				luaX:next(ls)
			else
				self:checknext(ls, "=")
			end
			local nexps = self:explist1(ls, e)
			if nexps ~= nvars then
				self:adjust_assign(ls, nvars, nexps, e)
				if nexps > nvars then
					ls.fs.freereg = ls.fs.freereg - (nexps - nvars) -- remove extra values
				end
			else
				luaK:setoneret(ls.fs, e) -- close last expression
				if compOpr ~= "OP_NOCOMOPR" then
					luaK:exp2val(ls.fs, lh.v)
					luaK:exp2val(ls.fs, e)
					luaK:codearith(ls.fs, compOpr, lh.v, e)
				end
				luaK:storevar(ls.fs, lh.v, e)
				return -- avoid default
			end
		end
		self:init_exp(e, "VNONRELOC", ls.fs.freereg - 1) -- default assignment
		luaK:storevar(ls.fs, lh.v, e)
	end

	------------------------------------------------------------------------
	-- parse condition in a repeat statement or an if control structure
	-- * used in repeatstat(), test_then_block()
	------------------------------------------------------------------------
	function luaY:cond(ls)
		-- cond -> exp
		local v = {} -- expdesc
		self:expr(ls, v) -- read condition
		if v.k == "VNIL" then
			v.k = "VFALSE"
		end -- 'falses' are all equal here
		luaK:goiftrue(ls.fs, v)
		return v.f
	end

	------------------------------------------------------------------------
	-- parse a break statement
	-- * used in statements()
	------------------------------------------------------------------------
	function luaY:breakstat(ls)
		-- stat -> BREAK
		local fs = ls.fs
		local bl = fs.bl
		local upval = false
		while bl and not bl.isbreakable do
			if bl.upval then
				upval = true
			end
			bl = bl.previous
		end
		if not bl then
			luaX:syntaxerror(ls, "no loop to break")
		end
		if upval then
			luaK:codeABC(fs, "OP_CLOSE", bl.nactvar, 0, 0)
		end
		bl.breaklist = luaK:concat(fs, bl.breaklist, luaK:jump(fs))
	end

	------------------------------------------------------------------------
	-- parse a continue statement
	-- * used in statements()
	------------------------------------------------------------------------
	function luaY:continuestat(ls)
		-- stat -> CONTINUE
		local fs = ls.fs
		local bl = fs.bl
		local upval = false
		while bl and not bl.isbreakable do
			if bl.upval then
				upval = true
			end
			bl = bl.previous
		end
		if not bl then
			luaX:syntaxerror(ls, "no loop to continue")
		end
		if upval then
			luaK:codeABC(fs, "OP_CLOSE", bl.nactvar, 0, 0)
		end
		luaK:codeAsBx(fs, "OP_JMP", 0, bl.breaklist.previous) -- This is correct from what I can tell from compiling Luau bytecode and testing it
	end

	------------------------------------------------------------------------
	-- parse a while-do control structure, body processed by block()
	-- * with dynamic array sizes, MAXEXPWHILE + EXTRAEXP limits imposed by
	--   the function's implementation can be removed
	-- * used in statements()
	------------------------------------------------------------------------
	function luaY:whilestat(ls, line)
		-- whilestat -> WHILE cond DO block END
		local fs = ls.fs
		local bl = {} -- BlockCnt
		luaX:next(ls) -- skip WHILE
		local whileinit = luaK:getlabel(fs)
		local condexit = self:cond(ls)
		self:enterblock(fs, bl, true)
		self:checknext(ls, "TK_DO")
		self:block(ls)
		luaK:patchlist(fs, luaK:jump(fs), whileinit)
		self:check_match(ls, "TK_END", "TK_WHILE", line)
		self:leaveblock(fs)
		luaK:patchtohere(fs, condexit) -- false conditions finish the loop
	end

	------------------------------------------------------------------------
	-- parse a repeat-until control structure, body parsed by chunk()
	-- * used in statements()
	------------------------------------------------------------------------
	function luaY:repeatstat(ls, line)
		-- repeatstat -> REPEAT block UNTIL cond
		local fs = ls.fs
		local repeat_init = luaK:getlabel(fs)
		local bl1, bl2 = {}, {} -- BlockCnt
		self:enterblock(fs, bl1, true) -- loop block
		self:enterblock(fs, bl2, false) -- scope block
		luaX:next(ls) -- skip REPEAT
		self:chunk(ls)
		self:check_match(ls, "TK_UNTIL", "TK_REPEAT", line)
		local condexit = self:cond(ls) -- read condition (inside scope block)
		if not bl2.upval then -- no upvalues?
			self:leaveblock(fs) -- finish scope
			luaK:patchlist(ls.fs, condexit, repeat_init) -- close the loop
		else -- complete semantics when there are upvalues
			self:breakstat(ls) -- if condition then break
			luaK:patchtohere(ls.fs, condexit) -- else...
			self:leaveblock(fs) -- finish scope...
			luaK:patchlist(ls.fs, luaK:jump(fs), repeat_init) -- and repeat
		end
		self:leaveblock(fs) -- finish loop
	end

	------------------------------------------------------------------------
	-- parse the single expressions needed in numerical for loops
	-- * used in fornum()
	------------------------------------------------------------------------
	function luaY:exp1(ls)
		local e = {} -- expdesc
		self:expr(ls, e)
		local k = e.k
		luaK:exp2nextreg(ls.fs, e)
		return k
	end

	------------------------------------------------------------------------
	-- parse a for loop body for both versions of the for loop
	-- * used in fornum(), forlist()
	------------------------------------------------------------------------
	function luaY:forbody(ls, base, line, nvars, isnum)
		-- forbody -> DO block
		local bl = {} -- BlockCnt
		local fs = ls.fs
		self:adjustlocalvars(ls, 3) -- control variables
		self:checknext(ls, "TK_DO")
		local prep = isnum and luaK:codeAsBx(fs, "OP_FORPREP", base, luaK.NO_JUMP) or luaK:jump(fs)
		self:enterblock(fs, bl, false) -- scope for declared variables
		self:adjustlocalvars(ls, nvars)
		luaK:reserveregs(fs, nvars)
		self:block(ls)
		self:leaveblock(fs) -- end of scope for declared variables
		luaK:patchtohere(fs, prep)
		local endfor = isnum and luaK:codeAsBx(fs, "OP_FORLOOP", base, luaK.NO_JUMP)
			or luaK:codeABC(fs, "OP_TFORLOOP", base, 0, nvars)
		luaK:fixline(fs, line) -- pretend that `OP_FOR' starts the loop
		luaK:patchlist(fs, isnum and endfor or luaK:jump(fs), prep + 1)
	end

	------------------------------------------------------------------------
	-- parse a numerical for loop, calls forbody()
	-- * used in forstat()
	------------------------------------------------------------------------
	function luaY:fornum(ls, varname, line)
		-- fornum -> NAME = exp1,exp1[,exp1] forbody
		local fs = ls.fs
		local base = fs.freereg
		self:new_localvarliteral(ls, "(for index)", 0)
		self:new_localvarliteral(ls, "(for limit)", 1)
		self:new_localvarliteral(ls, "(for step)", 2)
		self:new_localvar(ls, varname, 3)
		self:checknext(ls, "=")
		self:exp1(ls) -- initial value
		self:checknext(ls, ",")
		self:exp1(ls) -- limit
		if self:testnext(ls, ",") then
			self:exp1(ls) -- optional step
		else -- default step = 1
			luaK:codeABx(fs, "OP_LOADK", fs.freereg, luaK:numberK(fs, 1))
			luaK:reserveregs(fs, 1)
		end
		self:forbody(ls, base, line, 1, true)
	end

	------------------------------------------------------------------------
	-- parse a generic for loop, calls forbody()
	-- * used in forstat()
	------------------------------------------------------------------------
	function luaY:forlist(ls, indexname)
		-- forlist -> NAME {,NAME} IN explist1 forbody
		local fs = ls.fs
		local e = {} -- expdesc
		local nvars = 0
		local base = fs.freereg
		-- create control variables
		self:new_localvarliteral(ls, "(for generator)", nvars)
		nvars = nvars + 1
		self:new_localvarliteral(ls, "(for state)", nvars)
		nvars = nvars + 1
		self:new_localvarliteral(ls, "(for control)", nvars)
		nvars = nvars + 1
		-- create declared variables
		self:new_localvar(ls, indexname, nvars)
		nvars = nvars + 1
		while self:testnext(ls, ",") do
			self:new_localvar(ls, self:str_checkname(ls), nvars)
			nvars = nvars + 1
		end
		self:checknext(ls, "TK_IN")
		local line = ls.linenumber
		self:adjust_assign(ls, 3, self:explist1(ls, e), e)
		luaK:checkstack(fs, 3) -- extra space to call generator
		self:forbody(ls, base, line, nvars - 3, false)
	end

	------------------------------------------------------------------------
	-- initial parsing for a for loop, calls fornum() or forlist()
	-- * used in statements()
	------------------------------------------------------------------------
	function luaY:forstat(ls, line)
		-- forstat -> FOR (fornum | forlist) END
		local fs = ls.fs
		local bl = {} -- BlockCnt
		self:enterblock(fs, bl, true) -- scope for loop and control variables
		luaX:next(ls) -- skip `for'
		local varname = self:str_checkname(ls) -- first variable name
		local c = ls.t.token
		if c == "=" then
			self:fornum(ls, varname, line)
		elseif c == "," or c == "TK_IN" then
			self:forlist(ls, varname)
		else
			luaX:syntaxerror(ls, self:LUA_QL("=") .. " or " .. self:LUA_QL("in") .. " expected")
		end
		self:check_match(ls, "TK_END", "TK_FOR", line)
		self:leaveblock(fs) -- loop scope (`break' jumps to this point)
	end

	------------------------------------------------------------------------
	-- parse part of an if control structure, including the condition
	-- * used in ifstat()
	------------------------------------------------------------------------
	function luaY:test_then_block(ls)
		-- test_then_block -> [IF | ELSEIF] cond THEN block
		luaX:next(ls) -- skip IF or ELSEIF
		local condexit = self:cond(ls)
		self:checknext(ls, "TK_THEN")
		self:block(ls) -- `then' part
		return condexit
	end

	------------------------------------------------------------------------
	-- parse an if control structure
	-- * used in statements()
	------------------------------------------------------------------------
	function luaY:ifstat(ls, line)
		-- ifstat -> IF cond THEN block {ELSEIF cond THEN block} [ELSE block] END
		local fs = ls.fs
		local escapelist = luaK.NO_JUMP
		local flist = self:test_then_block(ls) -- IF cond THEN block
		while ls.t.token == "TK_ELSEIF" do
			escapelist = luaK:concat(fs, escapelist, luaK:jump(fs))
			luaK:patchtohere(fs, flist)
			flist = self:test_then_block(ls) -- ELSEIF cond THEN block
		end
		if ls.t.token == "TK_ELSE" then
			escapelist = luaK:concat(fs, escapelist, luaK:jump(fs))
			luaK:patchtohere(fs, flist)
			luaX:next(ls) -- skip ELSE (after patch, for correct line info)
			self:block(ls) -- 'else' part
		else
			escapelist = luaK:concat(fs, escapelist, flist)
		end
		luaK:patchtohere(fs, escapelist)
		self:check_match(ls, "TK_END", "TK_IF", line)
	end

	------------------------------------------------------------------------
	-- parse a local function statement
	-- * used in statements()
	------------------------------------------------------------------------
	function luaY:localfunc(ls)
		local v, b = {}, {} -- expdesc
		local fs = ls.fs
		self:new_localvar(ls, self:str_checkname(ls), 0)
		self:init_exp(v, "VLOCAL", fs.freereg)
		luaK:reserveregs(fs, 1)
		self:adjustlocalvars(ls, 1)
		self:body(ls, b, false, ls.linenumber)
		luaK:storevar(fs, v, b)
		-- debug information will only see the variable after this point!
		self:getlocvar(fs, fs.nactvar - 1).startpc = fs.pc
	end

	------------------------------------------------------------------------
	-- parse a local variable declaration statement
	-- * used in statements()
	------------------------------------------------------------------------
	function luaY:localstat(ls)
		-- stat -> LOCAL NAME {',' NAME} ['=' explist1]
		local nvars = 0
		local nexps
		local e = {} -- expdesc
		repeat
			self:new_localvar(ls, self:str_checkname(ls), nvars)
			nvars = nvars + 1
		until not self:testnext(ls, ",")
		if self:testnext(ls, "=") then
			nexps = self:explist1(ls, e)
		else
			e.k = "VVOID"
			nexps = 0
		end
		self:adjust_assign(ls, nvars, nexps, e)
		self:adjustlocalvars(ls, nvars)
	end

	------------------------------------------------------------------------
	-- parse a function name specification
	-- * used in funcstat()
	------------------------------------------------------------------------
	function luaY:funcname(ls, v)
		-- funcname -> NAME {field} [':' NAME]
		local needself = false
		self:singlevar(ls, v)
		while ls.t.token == "." do
			self:field(ls, v)
		end
		if ls.t.token == ":" then
			needself = true
			self:field(ls, v)
		end
		return needself
	end

	------------------------------------------------------------------------
	-- parse a function statement
	-- * used in statements()
	------------------------------------------------------------------------
	function luaY:funcstat(ls, line)
		-- funcstat -> FUNCTION funcname body
		local v, b = {}, {} -- expdesc
		luaX:next(ls) -- skip FUNCTION
		local needself = self:funcname(ls, v)
		self:body(ls, b, needself, line)
		luaK:storevar(ls.fs, v, b)
		luaK:fixline(ls.fs, line) -- definition 'happens' in the first line
	end

	------------------------------------------------------------------------
	-- parse a function call with no returns or an assignment statement
	-- * used in statements()
	------------------------------------------------------------------------
	function luaY:exprstat(ls)
		-- stat -> func | assignment
		local fs = ls.fs
		local v = {} -- LHS_assign
		v.v = {}
		self:primaryexp(ls, v.v)
		if v.v.k == "VCALL" then -- stat -> func
			luaP:SETARG_C(luaK:getcode(fs, v.v), 1) -- call statement uses no results
		else -- stat -> assignment
			v.prev = nil
			self:assignment(ls, v, 1)
		end
	end

	------------------------------------------------------------------------
	-- parse a return statement
	-- * used in statements()
	------------------------------------------------------------------------
	function luaY:retstat(ls)
		-- stat -> RETURN explist
		local fs = ls.fs
		local e = {} -- expdesc
		local first, nret -- registers with returned values
		luaX:next(ls) -- skip RETURN
		if self:block_follow(ls.t.token) or ls.t.token == ";" then
			first, nret = 0, 0 -- return no values
		else
			nret = self:explist1(ls, e) -- optional return values
			if self:hasmultret(e.k) then
				luaK:setmultret(fs, e)
				if e.k == "VCALL" and nret == 1 then -- tail call?
					luaP:SET_OPCODE(luaK:getcode(fs, e), "OP_TAILCALL")
					assert(luaP:GETARG_A(luaK:getcode(fs, e)) == fs.nactvar)
				end
				first = fs.nactvar
				nret = self.LUA_MULTRET -- return all values
			else
				if nret == 1 then -- only one single value?
					first = luaK:exp2anyreg(fs, e)
				else
					luaK:exp2nextreg(fs, e) -- values must go to the 'stack'
					first = fs.nactvar -- return all 'active' values
					assert(nret == fs.freereg - first)
				end
			end --if
		end --if
		luaK:ret(fs, first, nret)
	end

	------------------------------------------------------------------------
	-- initial parsing for statements, calls a lot of functions
	-- * returns boolean instead of 0|1
	-- * used in chunk()
	------------------------------------------------------------------------
	function luaY:statement(ls)
		local line = ls.linenumber -- may be needed for error messages
		local c = ls.t.token
		if c == "TK_IF" then -- stat -> ifstat
			self:ifstat(ls, line)
			return false
		elseif c == "TK_WHILE" then -- stat -> whilestat
			self:whilestat(ls, line)
			return false
		elseif c == "TK_DO" then -- stat -> DO block END
			luaX:next(ls) -- skip DO
			self:block(ls)
			self:check_match(ls, "TK_END", "TK_DO", line)
			return false
		elseif c == "TK_FOR" then -- stat -> forstat
			self:forstat(ls, line)
			return false
		elseif c == "TK_REPEAT" then -- stat -> repeatstat
			self:repeatstat(ls, line)
			return false
		elseif c == "TK_FUNCTION" then -- stat -> funcstat
			self:funcstat(ls, line)
			return false
		elseif c == "TK_LOCAL" then -- stat -> localstat
			luaX:next(ls) -- skip LOCAL
			if self:testnext(ls, "TK_FUNCTION") then -- local function?
				self:localfunc(ls)
			else
				self:localstat(ls)
			end
			return false
		elseif c == "TK_RETURN" then -- stat -> retstat
			self:retstat(ls)
			return true -- must be last statement
		elseif c == "TK_BREAK" then -- stat -> breakstat
			luaX:next(ls) -- skip BREAK
			self:breakstat(ls)
			return true -- must be last statement
		elseif c == "TK_CONTINUE" then -- stat -> continuestat
			luaX:next(ls) -- skip CONTINUE
			self:continuestat(ls)
			return true -- must be last statement
		else
			self:exprstat(ls)
			return false -- to avoid warnings
		end --if c
	end

	------------------------------------------------------------------------
	-- parse a chunk, which consists of a bunch of statements
	-- * used in parser(), body(), block(), repeatstat()
	------------------------------------------------------------------------
	function luaY:chunk(ls)
		-- chunk -> { stat [';'] }
		local islast = false
		self:enterlevel(ls)
		while not islast and not self:block_follow(ls.t.token) do
			islast = self:statement(ls)
			self:testnext(ls, ";")
			assert(ls.fs.f.maxstacksize >= ls.fs.freereg and ls.fs.freereg >= ls.fs.nactvar)
			ls.fs.freereg = ls.fs.nactvar -- free registers
		end
		self:leavelevel(ls)
	end

	-- }======================================================================
	return luaY
end

-- ======================================================================
-- Lua VM module: VM/LuaZ
-- ======================================================================
defs["VM/LuaZ"] = function(script, require)
	--# selene: allow(incorrect_standard_library_use, multiple_statements, shadowing, unused_variable, empty_if, divide_by_zero, unbalanced_assignments)
	--[[--------------------------------------------------------------------

  lzio.lua
  Lua buffered streams in Lua
  This file is part of Yueliang.

  Copyright (c) 2005-2006 Kein-Hong Man <khman@users.sf.net>
  The COPYRIGHT file describes the conditions
  under which this software may be distributed.

  See the ChangeLog for more information.

----------------------------------------------------------------------]]

	--[[--------------------------------------------------------------------
-- Notes:
-- * EOZ is implemented as a string, "EOZ"
-- * Format of z structure (ZIO)
--     z.n       -- bytes still unread
--     z.p       -- last read position position in buffer
--     z.reader  -- chunk reader function
--     z.data    -- additional data
-- * Current position, p, is now last read index instead of a pointer
--
-- Not implemented:
-- * luaZ_lookahead: used only in lapi.c:lua_load to detect binary chunk
-- * luaZ_read: used only in lundump.c:ezread to read +1 bytes
-- * luaZ_openspace: dropped; let Lua handle buffers as strings (used in
--   lundump.c:LoadString & lvm.c:luaV_concat)
-- * luaZ buffer macros: dropped; buffers are handled as strings
-- * lauxlib.c:getF reader implementation has an extraline flag to
--   skip over a shbang (#!) line, this is not implemented here
--
-- Added:
-- (both of the following are vaguely adapted from lauxlib.c)
-- * luaZ:make_getS: create Reader from a string
-- * luaZ:make_getF: create Reader that reads from a file
--
-- Changed in 5.1.x:
-- * Chunkreader renamed to Reader (ditto with Chunkwriter)
-- * Zio struct: no more name string, added Lua state for reader
--   (however, Yueliang readers do not require a Lua state)
----------------------------------------------------------------------]]

	local luaZ = {}

	------------------------------------------------------------------------
	-- * reader() should return a string, or nil if nothing else to parse.
	--   Additional data can be set only during stream initialization
	-- * Readers are handled in lauxlib.c, see luaL_load(file|buffer|string)
	-- * LUAL_BUFFERSIZE=BUFSIZ=512 in make_getF() (located in luaconf.h)
	-- * Original Reader typedef:
	--   const char * (*lua_Reader) (lua_State *L, void *ud, size_t *sz);
	-- * This Lua chunk reader implementation:
	--   returns string or nil, no arguments to function
	------------------------------------------------------------------------

	------------------------------------------------------------------------
	-- create a chunk reader from a source string
	------------------------------------------------------------------------
	function luaZ:make_getS(buff)
		local b = buff
		return function() -- chunk reader anonymous function here
			if not b then
				return nil
			end
			local data = b
			b = nil
			return data
		end
	end

	------------------------------------------------------------------------
	-- create a chunk reader from a source file
	------------------------------------------------------------------------

	function luaZ:make_getF(filename)
		local LUAL_BUFFERSIZE = 512
		local h = type(filename) == "string" and io.open(filename, "r") or filename
		if not h then
			return nil
		end
		return function() -- chunk reader anonymous function here
			if not h or io.type(h) == "closed file" then
				return nil
			end
			local buff = h:read(LUAL_BUFFERSIZE)
			if not buff then
				h:close()
				h = nil
			end
			return buff
		end
	end

	------------------------------------------------------------------------
	-- creates a zio input stream
	-- returns the ZIO structure, z
	------------------------------------------------------------------------
	function luaZ:init(reader, data, name)
		if not reader then
			return
		end
		local z = {}
		z.reader = reader
		z.data = data or ""
		z.name = name
		-- set up additional data for reading
		if not data or data == "" then
			z.n = 0
		else
			z.n = #data
		end
		z.p = 0
		return z
	end

	------------------------------------------------------------------------
	-- fill up input buffer
	------------------------------------------------------------------------
	function luaZ:fill(z)
		local buff = z.reader()
		z.data = buff
		if not buff or buff == "" then
			return "EOZ"
		end
		z.n, z.p = #buff - 1, 1
		return string.sub(buff, 1, 1)
	end

	------------------------------------------------------------------------
	-- get next character from the input stream
	-- * local n, p are used to optimize code generation
	------------------------------------------------------------------------
	function luaZ:zgetc(z)
		local n, p = z.n, z.p + 1
		if n > 0 then
			z.n, z.p = n - 1, p
			return string.sub(z.data, p, p)
		else
			return self:fill(z)
		end
	end

	return luaZ
end

-- ======================================================================
-- Lua VM module: VM/VirtualEnv
-- ======================================================================
defs["VM/VirtualEnv"] = function(script, require)
	local vEnv = getfenv()
	vEnv.script = nil

	return function()
		return vEnv
	end
end

-- ======================================================================
-- Lua VM module: VM/FiOne
-- ======================================================================
defs["VM/FiOne"] = function(script, require)
	--!native
	--!optimize 2
	--!nolint TableOperations
	--# selene: allow(multiple_statements, mixed_table)
	--[[
FiOne
Copyright (C) 2021  Rerumu

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.

You should have received a copy of the GNU General Public License
along with this program.  If not, see <http://www.gnu.org/licenses/>.
]]
	--

	local lua_wrap_state
	local stm_lua_func

	-- SETLIST config
	local FIELDS_PER_FLUSH = 50

	-- remap for better lookup
	local OPCODE_RM = {
		-- level 1
		[22] = 18, -- JMP
		[31] = 8, -- FORLOOP
		[33] = 28, -- TFORLOOP
		-- level 2
		[0] = 3, -- MOVE
		[1] = 13, -- LOADK
		[2] = 23, -- LOADBOOL
		[26] = 33, -- TEST
		-- level 3
		[12] = 1, -- ADD
		[13] = 6, -- SUB
		[14] = 10, -- MUL
		[15] = 16, -- DIV
		[16] = 20, -- MOD
		[17] = 26, -- POW
		[18] = 30, -- UNM
		[19] = 36, -- NOT
		-- level 4
		[3] = 0, -- LOADNIL
		[4] = 2, -- GETUPVAL
		[5] = 4, -- GETGLOBAL
		[6] = 7, -- GETTABLE
		[7] = 9, -- SETGLOBAL
		[8] = 12, -- SETUPVAL
		[9] = 14, -- SETTABLE
		[10] = 17, -- NEWTABLE
		[20] = 19, -- LEN
		[21] = 22, -- CONCAT
		[23] = 24, -- EQ
		[24] = 27, -- LT
		[25] = 29, -- LE
		[27] = 32, -- TESTSET
		[32] = 34, -- FORPREP
		[34] = 37, -- SETLIST
		-- level 5
		[11] = 5, -- SELF
		[28] = 11, -- CALL
		[29] = 15, -- TAILCALL
		[30] = 21, -- RETURN
		[35] = 25, -- CLOSE
		[36] = 31, -- CLOSURE
		[37] = 35, -- VARARG
	}

	-- opcode types for getting values
	local OPCODE_T = {
		[0] = "ABC",
		"ABx",
		"ABC",
		"ABC",
		"ABC",
		"ABx",
		"ABC",
		"ABx",
		"ABC",
		"ABC",
		"ABC",
		"ABC",
		"ABC",
		"ABC",
		"ABC",
		"ABC",
		"ABC",
		"ABC",
		"ABC",
		"ABC",
		"ABC",
		"ABC",
		"AsBx",
		"ABC",
		"ABC",
		"ABC",
		"ABC",
		"ABC",
		"ABC",
		"ABC",
		"ABC",
		"AsBx",
		"AsBx",
		"ABC",
		"ABC",
		"ABC",
		"ABx",
		"ABC",
	}

	local OPCODE_M = {
		[0] = { b = "OpArgR", c = "OpArgN" },
		{ b = "OpArgK", c = "OpArgN" },
		{ b = "OpArgU", c = "OpArgU" },
		{ b = "OpArgR", c = "OpArgN" },
		{ b = "OpArgU", c = "OpArgN" },
		{ b = "OpArgK", c = "OpArgN" },
		{ b = "OpArgR", c = "OpArgK" },
		{ b = "OpArgK", c = "OpArgN" },
		{ b = "OpArgU", c = "OpArgN" },
		{ b = "OpArgK", c = "OpArgK" },
		{ b = "OpArgU", c = "OpArgU" },
		{ b = "OpArgR", c = "OpArgK" },
		{ b = "OpArgK", c = "OpArgK" },
		{ b = "OpArgK", c = "OpArgK" },
		{ b = "OpArgK", c = "OpArgK" },
		{ b = "OpArgK", c = "OpArgK" },
		{ b = "OpArgK", c = "OpArgK" },
		{ b = "OpArgK", c = "OpArgK" },
		{ b = "OpArgR", c = "OpArgN" },
		{ b = "OpArgR", c = "OpArgN" },
		{ b = "OpArgR", c = "OpArgN" },
		{ b = "OpArgR", c = "OpArgR" },
		{ b = "OpArgR", c = "OpArgN" },
		{ b = "OpArgK", c = "OpArgK" },
		{ b = "OpArgK", c = "OpArgK" },
		{ b = "OpArgK", c = "OpArgK" },
		{ b = "OpArgR", c = "OpArgU" },
		{ b = "OpArgR", c = "OpArgU" },
		{ b = "OpArgU", c = "OpArgU" },
		{ b = "OpArgU", c = "OpArgU" },
		{ b = "OpArgU", c = "OpArgN" },
		{ b = "OpArgR", c = "OpArgN" },
		{ b = "OpArgR", c = "OpArgN" },
		{ b = "OpArgN", c = "OpArgU" },
		{ b = "OpArgU", c = "OpArgU" },
		{ b = "OpArgN", c = "OpArgN" },
		{ b = "OpArgU", c = "OpArgN" },
		{ b = "OpArgU", c = "OpArgN" },
	}

	local intiger_types = {
		[1] = buffer.readu8,
		[2] = buffer.readu16,
		[4] = buffer.readu32,
	}

	local intiger_write_type = {
		[1] = buffer.writeu8,
		[2] = buffer.writeu16,
		[4] = buffer.writeu32,
	}

	-- int rd_int(string src, int s, int e)
	-- @src - Source binary string
	-- @s - Start index of a little endian integer
	-- @e - End index of the integer
	local function rd_int(src, s, e)
		return intiger_types[e - s](src, s)
	end

	-- number big_endian(string src, int s)
	-- @callback - Function to be called after bitswap
	-- @byte_count - Lenght of the number
	local function big_endian(callback, byte_count)
		return function(src, s, e)
			local e, write = (e or byte_count) * 8, intiger_write_type[e]
			write(src, s, bit32.rshift(bit32.byteswap(rd_int(src, s, e)), 32 - e))
			local n2 = callback(src, s)
			write(src, s, bit32.rshift(bit32.byteswap(rd_int(src, s, e)), 32 - e))

			return n2
		end
	end

	-- to avoid nested ifs in deserializing
	local float_types = {
		[4] = { little = buffer.readf32, big = big_endian(buffer.readf32) },
		[8] = { little = buffer.readf64, big = big_endian(buffer.readf64) },
	}

	-- byte stm_byte(Stream S)
	-- @S - Stream object to read from
	local function stm_byte(S)
		local idx = S.index
		local bt = buffer.readu8(S.source, idx)

		S.index = idx + 1
		return bt
	end

	-- string stm_string(Stream S, int len)
	-- @S - Stream object to read from
	-- @len - Length of string being read
	local function stm_string(S, len)
		local str = buffer.readstring(S.source, S.index, len)

		S.index += len
		return str
	end

	-- string stm_lstring(Stream S)
	-- @S - Stream object to read from
	local function stm_lstring(S)
		local len = S:s_szt()
		local str

		if len ~= 0 then
			str = string.sub(stm_string(S, len), 1, -2)
		end

		return str
	end

	-- fn cst_int_rdr(string src, int len, fn func)
	-- @len - Length of type for reader
	-- @func - Reader callback
	local function cst_int_rdr(len, func)
		return function(S)
			local pos = S.index + len
			local int = func(S.source, S.index, pos)
			S.index = pos

			return int
		end
	end

	-- fn cst_flt_rdr(string src, int len, fn func)
	-- @len - Length of type for reader
	-- @func - Reader callback
	local function cst_flt_rdr(len, func)
		return function(S)
			local flt = func(S.source, S.index)
			S.index = S.index + len

			return flt
		end
	end

	local function stm_inst_list(S)
		local len = S:s_int()
		local list = table.create(len)

		for i = 1, len do
			local ins = S:s_ins()
			local op = bit32.band(ins, 0x3F)
			local args = OPCODE_T[op]
			local mode = OPCODE_M[op]
			local data = { value = ins, op = OPCODE_RM[op], A = bit32.band(bit32.rshift(ins, 6), 0xFF) }

			if args == "ABC" then
				data.B = bit32.band(bit32.rshift(ins, 23), 0x1FF)
				data.C = bit32.band(bit32.rshift(ins, 14), 0x1FF)
				data.is_KB = mode.b == "OpArgK" and data.B > 0xFF -- post process optimization
				data.is_KC = mode.c == "OpArgK" and data.C > 0xFF

				if op == 10 then -- decode NEWTABLE array size, store it as constant value
					local e = bit32.band(bit32.rshift(data.B, 3), 31)
					if e == 0 then
						data.const = data.B
					else
						data.const = bit32.lshift(bit32.band(data.B, 7) + 8, e - 1)
					end
				end
			elseif args == "ABx" then
				data.Bx = bit32.band(bit32.rshift(ins, 14), 0x3FFFF)
				data.is_K = mode.b == "OpArgK"
			elseif args == "AsBx" then
				data.sBx = bit32.band(bit32.rshift(ins, 14), 0x3FFFF) - 131071
			end

			list[i] = data
		end

		return list
	end

	local function stm_const_list(S)
		local len = S:s_int()
		local list = table.create(len)

		for i = 1, len do
			local tt = stm_byte(S)
			local k

			if tt == 1 then
				k = stm_byte(S) ~= 0
			elseif tt == 3 then
				k = S:s_num()
			elseif tt == 4 then
				k = stm_lstring(S)
			end

			list[i] = k -- offset +1 during instruction decode
		end

		return list
	end

	local function stm_sub_list(S, src)
		local len = S:s_int()
		local list = table.create(len)

		for i = 1, len do
			list[i] = stm_lua_func(S, src) -- offset +1 in CLOSURE
		end

		return list
	end

	local function stm_line_list(S)
		local len = S:s_int()
		local list = table.create(len)

		for i = 1, len do
			list[i] = S:s_int()
		end

		return list
	end

	local function stm_loc_list(S)
		local len = S:s_int()
		local list = table.create(len)

		for i = 1, len do
			list[i] = { varname = stm_lstring(S), startpc = S:s_int(), endpc = S:s_int() }
		end

		return list
	end

	local function stm_upval_list(S)
		local len = S:s_int()
		local list = table.create(len)

		for i = 1, len do
			list[i] = stm_lstring(S)
		end

		return list
	end

	function stm_lua_func(S, psrc)
		local proto = {}
		local src = stm_lstring(S) or psrc -- source is propagated

		proto.source = src -- source name

		S:s_int() -- line defined
		S:s_int() -- last line defined

		proto.num_upval = stm_byte(S) -- num upvalues
		proto.num_param = stm_byte(S) -- num params

		proto.is_vararg = stm_byte(S) -- vararg flag
		proto.max_stack = stm_byte(S) -- max stack size

		proto.code = stm_inst_list(S)
		proto.const = stm_const_list(S)
		proto.subs = stm_sub_list(S, src)
		proto.lines = stm_line_list(S)

		stm_loc_list(S)
		stm_upval_list(S)

		-- post process optimization
		proto.needs_arg = bit32.band(proto.is_vararg, 0x5) == 0x5
		for _, v in ipairs(proto.code) do
			if v.is_K then
				v.const = proto.const[v.Bx + 1] -- offset for 1 based index
			else
				if v.is_KB then
					v.const_B = proto.const[v.B - 0xFF]
				end

				if v.is_KC then
					v.const_C = proto.const[v.C - 0xFF]
				end
			end
		end

		return proto
	end

	local function lua_bc_to_state(src)
		-- func reader
		local rdr_func

		-- header flags
		local little
		local size_int
		local size_szt
		local size_ins
		local size_num
		local flag_int

		-- stream object
		local stream = {
			-- data
			index = 0,
			source = typeof(src) == "buffer" and src or buffer.fromstring(src),
		}

		assert(stm_string(stream, 4) == "\27Lua", "invalid Lua signature")
		assert(stm_byte(stream) == 0x51, "invalid Lua version")
		assert(stm_byte(stream) == 0, "invalid Lua format")

		little = stm_byte(stream) ~= 0
		size_int = stm_byte(stream)
		size_szt = stm_byte(stream)
		size_ins = stm_byte(stream)
		size_num = stm_byte(stream)
		flag_int = stm_byte(stream) ~= 0

		rdr_func = little and rd_int or big_endian(rd_int)
		stream.s_int = cst_int_rdr(size_int, rdr_func)
		stream.s_szt = cst_int_rdr(size_szt, rdr_func)
		stream.s_ins = cst_int_rdr(size_ins, rdr_func)

		if flag_int then
			stream.s_num = cst_int_rdr(size_num, rdr_func)
		elseif float_types[size_num] then
			stream.s_num = cst_flt_rdr(size_num, float_types[size_num][little and "little" or "big"])
		else
			error("unsupported float size")
		end

		return stm_lua_func(stream, "@virtual")
	end

	local function close_lua_upvalues(list, index)
		for i, uv in pairs(list) do
			if uv.index >= index then
				uv.value = uv.store[uv.index] -- store value
				uv.store = uv
				uv.index = "value" -- self reference
				list[i] = nil
			end
		end
	end

	local function open_lua_upvalue(list, index, memory)
		local prev = list[index]

		if not prev then
			prev = { index = index, store = memory }
			list[index] = prev
		end

		return prev
	end

	local function on_lua_error(failed, err)
		local src = failed.source
		local line = failed.lines[failed.pc - 1]

		error(string.format("%s:%i: %s", src, line, err), 0)
	end

	-- ccuser44 added multithreading support
	-- TODO: Create multiple threads for closure and use a module and/or round robin load balancer to distribute usage
	local isClient, actorContainer
	local function new_threaded_closure(proto, env, upval)
		isClient = isClient or game:GetService("RunService"):IsClient()
		actorContainer = actorContainer or script
		local actor = Instance.new("Actor")
		local clone = script:Clone()
		local runner = script[isClient and "LocalRunner" or "Runner"]:Clone()
		local event = Instance.new("BindableEvent")
		local tag = 0

		for _, v in clone:GetChildren() do
			if v:IsA("Actor") then
				v:Destroy()
			end
		end

		event.Name = "ReturnPass"
		event.Parent = runner
		clone.Parent = runner
		runner.Disabled = false
		runner.Parent = actor
		actor.Name = "MultithreadRunner_" .. tostring(math.random())
		actor.Parent = actorContainer

		task.defer(actor.SendMessage, actor, "wrap_state", proto, env, upval)

		task.wait()

		return function(...)
			tag = tag + 1
			local currentTag = tag
			local routine = coroutine.running()
			local connection = event.Event:Connect(function(eventTag, ...)
				if eventTag == currentTag then
					coroutine.resume(routine, ...)
				end
			end)

			task.defer(actor.SendMessage, actor, "run_callback", currentTag, ...)

			local args = table.pack(coroutine.yield())
			connection:Disconnect()

			if not args[1] then
				error(args[2], 2)
			end

			return table.unpack(args, 2, args.n)
		end
	end

	local function run_lua_func(state, env, upvals)
		local code = state.code
		local subs = state.subs
		local vararg = state.vararg

		local top_index = -1
		local open_list = {}
		local memory = state.memory
		local pc = state.pc

		while true do
			local inst = code[pc]
			local op = inst.op
			pc = pc + 1

			if op < 18 then
				if op < 8 then
					if op < 3 then
						if op < 1 then
							--[[LOADNIL]]
							for i = inst.A, inst.B do
								memory[i] = nil
							end
						elseif op > 1 then
							--[[GETUPVAL]]
							local uv = upvals[inst.B]

							memory[inst.A] = uv.store[uv.index]
						else
							--[[ADD]]
							local lhs, rhs

							if inst.is_KB then
								lhs = inst.const_B
							else
								lhs = memory[inst.B]
							end

							if inst.is_KC then
								rhs = inst.const_C
							else
								rhs = memory[inst.C]
							end

							memory[inst.A] = lhs + rhs
						end
					elseif op > 3 then
						if op < 6 then
							if op > 4 then
								--[[SELF]]
								local A = inst.A
								local B = inst.B
								local index

								if inst.is_KC then
									index = inst.const_C
								else
									index = memory[inst.C]
								end

								memory[A + 1] = memory[B]
								memory[A] = memory[B][index]
							else
								--[[GETGLOBAL]]
								memory[inst.A] = env[inst.const]
							end
						elseif op > 6 then
							--[[GETTABLE]]
							local index

							if inst.is_KC then
								index = inst.const_C
							else
								index = memory[inst.C]
							end

							memory[inst.A] = memory[inst.B][index]
						else
							--[[SUB]]
							local lhs, rhs

							if inst.is_KB then
								lhs = inst.const_B
							else
								lhs = memory[inst.B]
							end

							if inst.is_KC then
								rhs = inst.const_C
							else
								rhs = memory[inst.C]
							end

							memory[inst.A] = lhs - rhs
						end
					else --[[MOVE]]
						memory[inst.A] = memory[inst.B]
					end
				elseif op > 8 then
					if op < 13 then
						if op < 10 then
							--[[SETGLOBAL]]
							env[inst.const] = memory[inst.A]
						elseif op > 10 then
							if op < 12 then
								--[[CALL]]
								local A = inst.A
								local B = inst.B
								local C = inst.C
								local params

								if B == 0 then
									params = top_index - A
								else
									params = B - 1
								end

								local ret_list = table.pack(memory[A](table.unpack(memory, A + 1, A + params)))
								local ret_num = ret_list.n

								if C == 0 then
									top_index = A + ret_num - 1
								else
									ret_num = C - 1
								end

								table.move(ret_list, 1, ret_num, A, memory)
							else
								--[[SETUPVAL]]
								local uv = upvals[inst.B]

								uv.store[uv.index] = memory[inst.A]
							end
						else
							--[[MUL]]
							local lhs, rhs

							if inst.is_KB then
								lhs = inst.const_B
							else
								lhs = memory[inst.B]
							end

							if inst.is_KC then
								rhs = inst.const_C
							else
								rhs = memory[inst.C]
							end

							memory[inst.A] = lhs * rhs
						end
					elseif op > 13 then
						if op < 16 then
							if op > 14 then
								--[[TAILCALL]]
								local A = inst.A
								local B = inst.B
								local params

								if B == 0 then
									params = top_index - A
								else
									params = B - 1
								end

								close_lua_upvalues(open_list, 0)

								return memory[A](table.unpack(memory, A + 1, A + params))
							else
								--[[SETTABLE]]
								local index, value

								if inst.is_KB then
									index = inst.const_B
								else
									index = memory[inst.B]
								end

								if inst.is_KC then
									value = inst.const_C
								else
									value = memory[inst.C]
								end

								memory[inst.A][index] = value
							end
						elseif op > 16 then
							--[[NEWTABLE]]
							memory[inst.A] = table.create(inst.const) -- inst.const contains array size
						else
							--[[DIV]]
							local lhs, rhs

							if inst.is_KB then
								lhs = inst.const_B
							else
								lhs = memory[inst.B]
							end

							if inst.is_KC then
								rhs = inst.const_C
							else
								rhs = memory[inst.C]
							end

							memory[inst.A] = lhs / rhs
						end
					else
						--[[LOADK]]
						memory[inst.A] = inst.const
					end
				else
					--[[FORLOOP]]
					local A = inst.A
					local step = memory[A + 2]
					local index = memory[A] + step
					local limit = memory[A + 1]
					local loops

					if step >= 0 then
						loops = index <= limit
					else
						loops = index >= limit
					end

					if loops then
						memory[A] = index
						memory[A + 3] = index
						pc = pc + inst.sBx
					end
				end
			elseif op > 18 then
				if op < 28 then
					if op < 23 then
						if op < 20 then
							--[[LEN]]
							memory[inst.A] = #memory[inst.B]
						elseif op > 20 then
							if op < 22 then
								--[[RETURN]]
								local A = inst.A
								local B = inst.B
								local len

								if B == 0 then
									len = top_index - A + 1
								else
									len = B - 1
								end

								close_lua_upvalues(open_list, 0)

								return table.unpack(memory, A, A + len - 1)
							else
								--[[CONCAT]]
								local B, C = inst.B, inst.C
								local success, str = pcall(table.concat, memory, "", B, C)

								if not success then
									str = memory[B]

									for i = B + 1, C do
										str = str .. memory[i]
									end
								end

								memory[inst.A] = str
							end
						else
							--[[MOD]]
							local lhs, rhs

							if inst.is_KB then
								lhs = inst.const_B
							else
								lhs = memory[inst.B]
							end

							if inst.is_KC then
								rhs = inst.const_C
							else
								rhs = memory[inst.C]
							end

							memory[inst.A] = lhs % rhs
						end
					elseif op > 23 then
						if op < 26 then
							if op > 24 then
								--[[CLOSE]]
								close_lua_upvalues(open_list, inst.A)
							else
								--[[EQ]]
								local lhs, rhs

								if inst.is_KB then
									lhs = inst.const_B
								else
									lhs = memory[inst.B]
								end

								if inst.is_KC then
									rhs = inst.const_C
								else
									rhs = memory[inst.C]
								end

								if (lhs == rhs) == (inst.A ~= 0) then
									pc = pc + code[pc].sBx
								end

								pc = pc + 1
							end
						elseif op > 26 then
							--[[LT]]
							local lhs, rhs

							if inst.is_KB then
								lhs = inst.const_B
							else
								lhs = memory[inst.B]
							end

							if inst.is_KC then
								rhs = inst.const_C
							else
								rhs = memory[inst.C]
							end

							if (lhs < rhs) == (inst.A ~= 0) then
								pc = pc + code[pc].sBx
							end

							pc = pc + 1
						else
							--[[POW]]
							local lhs, rhs

							if inst.is_KB then
								lhs = inst.const_B
							else
								lhs = memory[inst.B]
							end

							if inst.is_KC then
								rhs = inst.const_C
							else
								rhs = memory[inst.C]
							end

							memory[inst.A] = lhs ^ rhs
						end
					else
						--[[LOADBOOL]]
						memory[inst.A] = inst.B ~= 0

						if inst.C ~= 0 then
							pc = pc + 1
						end
					end
				elseif op > 28 then
					if op < 33 then
						if op < 30 then
							--[[LE]]
							local lhs, rhs

							if inst.is_KB then
								lhs = inst.const_B
							else
								lhs = memory[inst.B]
							end

							if inst.is_KC then
								rhs = inst.const_C
							else
								rhs = memory[inst.C]
							end

							if (lhs <= rhs) == (inst.A ~= 0) then
								pc = pc + code[pc].sBx
							end

							pc = pc + 1
						elseif op > 30 then
							if op < 32 then
								--[[CLOSURE]]
								local sub = subs[inst.Bx + 1] -- offset for 1 based index
								local nups = sub.num_upval
								local uvlist

								if nups ~= 0 then
									uvlist = table.create(nups - 1)

									for i = 1, nups do
										local pseudo = code[pc + i - 1]

										if pseudo.op == OPCODE_RM[0] then -- @MOVE
											uvlist[i - 1] = open_lua_upvalue(open_list, pseudo.B, memory)
										elseif pseudo.op == OPCODE_RM[4] then -- @GETUPVAL
											uvlist[i - 1] = upvals[pseudo.B]
										end
									end

									pc = pc + nups
								end

								memory[inst.A] = (
									sub.source
									and string.sub(sub.source, 1, 39) == "SUPER_SECRET_ADONIS_MULTITHREAD_PREFIX_"
								)
										and new_threaded_closure(sub, env, uvlist)
									or lua_wrap_state(sub, env, uvlist)
							else
								--[[TESTSET]]
								local A = inst.A
								local B = inst.B

								if (not memory[B]) ~= (inst.C ~= 0) then
									memory[A] = memory[B]
									pc = pc + code[pc].sBx
								end
								pc = pc + 1
							end
						else
							--[[UNM]]
							memory[inst.A] = -memory[inst.B]
						end
					elseif op > 33 then
						if op < 36 then
							if op > 34 then
								--[[VARARG]]
								local A = inst.A
								local len = inst.B

								if len == 0 then
									len = vararg.len
									top_index = A + len - 1
								end

								table.move(vararg.list, 1, len, A, memory)
							else
								--[[FORPREP]]
								local A = inst.A
								local init, limit, step

								init = assert(tonumber(memory[A]), "`for` initial value must be a number")
								limit = assert(tonumber(memory[A + 1]), "`for` limit must be a number")
								step = assert(tonumber(memory[A + 2]), "`for` step must be a number")

								memory[A] = init - step
								memory[A + 1] = limit
								memory[A + 2] = step

								pc = pc + inst.sBx
							end
						elseif op > 36 then
							--[[SETLIST]]
							local A = inst.A
							local C = inst.C
							local len = inst.B
							local tab = memory[A]
							local offset

							if len == 0 then
								len = top_index - A
							end

							if C == 0 then
								C = inst[pc].value
								pc = pc + 1
							end

							offset = (C - 1) * FIELDS_PER_FLUSH

							table.move(memory, A + 1, A + len, offset + 1, tab)
						else
							--[[NOT]]
							memory[inst.A] = not memory[inst.B]
						end
					else
						--[[TEST]]
						if (not memory[inst.A]) ~= (inst.C ~= 0) then
							pc = pc + code[pc].sBx
						end
						pc = pc + 1
					end
				else
					--[[TFORLOOP]]
					local A = inst.A
					local func = memory[A]
					local state = memory[A + 1]
					local index = memory[A + 2]
					local base = A + 3
					local vals

					-- === Luau compatibility - General iteration begin ===
					-- // ccuser44 added support for generic iteration
					-- (Please don't use general iteration in vanilla Lua code)
					if not index and not state and type(func) == "table" then
						local metatable = pcall(getmetatable, func) and getmetatable(func)

						if not (type(metatable) == "table" and rawget(metatable, "__call")) then
							func, state, index =
								(type(metatable) == "table" and rawget(metatable, "__iter") or next), func, nil
							memory[A], memory[A + 1], memory[A + 2] = func, state, index
						end
					end
					-- === Luau compatibility - General iteration end ===

					vals = { func(state, index) }

					table.move(vals, 1, inst.C, base, memory)

					if memory[base] ~= nil then
						memory[A + 2] = memory[base]
						pc = pc + code[pc].sBx
					end

					pc = pc + 1
				end
			else
				--[[JMP]]
				pc = pc + inst.sBx
			end

			state.pc = pc
		end
	end

	function lua_wrap_state(proto, env, upval)
		local function wrapped(...)
			local passed = table.pack(...)
			local memory = table.create(proto.max_stack)
			local vararg = { len = 0, list = {} }

			table.move(passed, 1, proto.num_param, 0, memory)

			if proto.num_param < passed.n then
				local start = proto.num_param + 1
				local len = passed.n - proto.num_param

				vararg.len = len
				table.move(passed, start, start + len - 1, 1, vararg.list)
			end

			if proto.needs_arg then
				memory[proto.num_param] = { n = vararg.len, table.unpack(vararg.list, 1, vararg.len) }
			end

			local state = { vararg = vararg, memory = memory, code = proto.code, subs = proto.subs, pc = 1 }

			local result = table.pack(pcall(run_lua_func, state, env, upval))

			if result[1] then
				return table.unpack(result, 2, result.n)
			else
				local failed = { pc = state.pc, source = proto.source, lines = proto.lines }

				on_lua_error(failed, result[2])

				return
			end
		end

		return wrapped
	end

	return setmetatable({
		bc_to_state = lua_bc_to_state,
		wrap_state = lua_wrap_state,
		OPCODE_RM = OPCODE_RM,
		OPCODE_T = OPCODE_T,
		OPCODE_M = OPCODE_M,
	}, {
		__call = function(_, BCode, Env) -- Backwards compatibility for legacy rerubi usage
			return lua_wrap_state(lua_bc_to_state(BCode), Env or {})
		end,
	})
end

-- ======================================================================
-- Module shim: makes the bundled modules require() each other
-- ======================================================================
local NodeMT = {}
NodeMT.__index = function(self, key)
	return rawget(self, "_c")[key]
end
local function newNode(name, parent)
	local n = setmetatable({ Name = name, Parent = parent, _c = {} }, NodeMT)
	if parent then
		rawget(parent, "_c")[name] = n
	end
	return n
end
local root = newNode("vLoader", nil)
for path, fn in pairs(defs) do
	local node = root
	if path ~= "" then
		for _, part in ipairs(string.split(path, "/")) do
			node = rawget(node, "_c")[part] or newNode(part, node)
		end
	end
	rawset(node, "_fn", fn)
end
local cache = {}
local shimRequire
shimRequire = function(target)
	if getmetatable(target) == NodeMT then
		local hit = cache[target]
		if hit then
			return hit.value
		end
		local fn = rawget(target, "_fn")
		if not fn then
			error("[vLoader bundle] '" .. tostring(target.Name) .. "' is not a module", 2)
		end
		local value = fn(target, shimRequire)
		cache[target] = { value = value }
		return value
	end
	return realRequire(target)
end

-- ======================================================================
-- Runtime: vLoader.require / run / import (src/runtime.lua)
-- ======================================================================
--[[
	runtime.lua: the layer that makes vLoader usable without Marketplace assets,
	modules in the game, or LoadStringEnabled.

	Roblox cannot set Script.Source at runtime, so scripts inside a loaded model
	are created empty and their source text is kept in a table. This layer then
	compiles that text itself and runs it, either with native loadstring (if the
	game happens to have it) or with the embedded Lua VM.

	Added to the vLoader API:
	  vLoader.require(instance)        require() replacement for loaded modules
	  vLoader.run(instance)            runs every server Script under `instance`
	  vLoader.loadstring(source, env)  compile source (native or embedded VM)
	  vLoader.import(url, options?)    download a model and load it; the one-call replacement
	                                   for require(<marketplace asset id>)
	  load / loadXML / loadBinary      accept an extra option:  Run = true
]]

-- The build script puts this file after the bundled modules, so `shimRequire`,
-- `root` and `realRequire` already exist here.
local vLoader = shimRequire(root)

----------------------------------------------------------------------
-- State
----------------------------------------------------------------------

local globals = getfenv()
local sourceOf = setmetatable({}, { __mode = "k" }) -- script instance -> source text
local resultOf = setmetatable({}, { __mode = "k" }) -- module instance -> { value = ... }
local vmCompile -- embedded VM, loaded on first use

----------------------------------------------------------------------
-- Compiling
----------------------------------------------------------------------

local nativeLoadstring = false
do
	local ok, probe = pcall(function()
		return loadstring("return 1")
	end)
	nativeLoadstring = ok and type(probe) == "function"
end

local function getVM()
	if not vmCompile then
		vmCompile = shimRequire(rawget(root, "_c").VM)
	end
	return vmCompile
end

-- Returns a function, or nil and an error message.
local function compile(source: string, env: { [any]: any }, chunkName: string)
	if nativeLoadstring then
		local fn, err = loadstring(source, chunkName)
		if not fn then
			return nil, err
		end
		setfenv(fn, env)
		return fn
	end
	return getVM()(source, env)
end

----------------------------------------------------------------------
-- Running loaded scripts
----------------------------------------------------------------------

local virtualRequire

-- Globals for a loaded script: `script` and `require` are replaced, the rest
-- falls through to the real environment.
local function makeEnv(scriptInstance)
	return setmetatable({ script = scriptInstance, require = virtualRequire }, { __index = globals })
end

local function compileScript(scriptInstance)
	return compile(sourceOf[scriptInstance], makeEnv(scriptInstance), "=" .. scriptInstance:GetFullName())
end

virtualRequire = function(target)
	if typeof(target) ~= "Instance" or not sourceOf[target] then
		return realRequire(target) -- real modules and asset ids behave as normal
	end

	local cached = resultOf[target]
	if cached then
		return cached.value
	end

	local fn, err = compileScript(target)
	if not fn then
		error(tostring(err), 2)
	end
	local value = fn()
	if value == nil then
		error("Module code did not return exactly one value: " .. target:GetFullName(), 2)
	end
	resultOf[target] = { value = value }
	return value
end

-- vLoader calls this for every Script/LocalScript/ModuleScript in the model.
local function scriptBuilder(spec)
	local instance = Instance.new(spec.type)
	sourceOf[instance] = spec.source
	if spec.runcontext then
		pcall(function()
			instance.RunContext = spec.runcontext
		end)
	end
	return instance
end

----------------------------------------------------------------------
-- Public API
----------------------------------------------------------------------

function vLoader.run(container: Instance)
	local targets = {}
	if container:IsA("Script") then
		table.insert(targets, container)
	end
	for _, descendant in ipairs(container:GetDescendants()) do
		if descendant:IsA("Script") then
			table.insert(targets, descendant)
		end
	end

	for _, target in ipairs(targets) do
		local disabled = false
		pcall(function()
			disabled = target.Enabled == false
		end)
		if sourceOf[target] and not disabled then
			local fn, err = compileScript(target)
			if fn then
				task.spawn(fn)
			else
				warn("[vLoader] " .. target:GetFullName() .. ": " .. tostring(err))
			end
		end
	end
end

for _, name in ipairs({ "load", "loadXML", "loadBinary" }) do
	local original = vLoader[name]
	vLoader[name] = function(data, options)
		options = options and table.clone(options) or {}
		local autoRun = options.Run == true
		options.Run = nil
		options.ScriptBuilder = options.ScriptBuilder or scriptBuilder

		local instances, report = original(data, options)
		if autoRun and instances then
			for _, instance in ipairs(instances) do
				vLoader.run(instance)
			end
		end
		return instances, report
	end
end

-- Downloads a model from `url` and loads it. For a model whose first item is a
-- ModuleScript this returns what that module returns (so it can replace
-- require(<asset id>) directly); for any other model it returns the instances.
function vLoader.import(url: string, options)
	local ok, data = pcall(function()
		return game:GetService("HttpService"):GetAsync(url)
	end)
	if not ok then
		error("[vLoader] could not download " .. url .. ": " .. tostring(data), 2)
	end

	local instances = vLoader.load(data, options)
	local first = instances and instances[1]
	if first and first:IsA("ModuleScript") then
		return virtualRequire(first)
	end
	return instances
end

vLoader.require = virtualRequire
vLoader.loadstring = function(source: string, env)
	return compile(source, env or makeEnv(nil), "=vLoader")
end

shared.vLoader = vLoader
return vLoader
