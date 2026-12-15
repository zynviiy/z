local realRequire = require
local defs = {}

defs[''] = function(script, require)
    local Loader = require(script.Core.Loader)
    local Document = require(script.Core.Document)
    local PropertyParser = require(script.Serialization.PropertyParser)
    local TypeDecoder = require(script.Binary.TypeDecoder)
    local VERSION = '1.1.0'
    local zLoader = {}

    function zLoader.load(data, options)
        return Loader.load(data, options)
    end
    function zLoader.parse(data, options)
        return Loader.parse(data, options)
    end
    function zLoader.validate(data, options)
        return Loader.validate(data, options)
    end
    function zLoader.loadXML(xml, options)
        return Loader.load(xml, options, 'xml')
    end
    function zLoader.loadBinary(binary, options)
        return Loader.load(binary, options, 'binary')
    end
    function zLoader.parseXML(xml, options)
        return Loader.parse(xml, options, 'xml')
    end
    function zLoader.parseBinary(binary, options)
        return Loader.parse(binary, options, 'binary')
    end
    function zLoader.detectFormat(data)
        return Document.detect(data)
    end
    function zLoader.getVersion()
        return VERSION
    end
    function zLoader.createRegistry()
        return PropertyParser.createRegistry()
    end
    function zLoader.createBinaryRegistry()
        return TypeDecoder.createRegistry()
    end

    zLoader.TypeRegistry = require(script.Properties.TypeRegistry)
    zLoader.PropertyMap = require(script.Properties.PropertyMap)
    zLoader.Diagnostics = require(script.Utilities.Diagnostics)

    return zLoader
end
defs['Binary/ChunkReader'] = function(script, require)
    local Reader = require(script.Parent.Reader)
    local Compression = require(script.Parent.Compression)
    local ChunkReader = {}

    ChunkReader.__index = ChunkReader

    local MAGIC = '<roblox!'
    local SIGNATURE = '\137\255\r\n\26\n'
    local HEADER_SIZE = 32
    local CHUNK_HEADER_SIZE = 16
    local END_MAGIC = '</roblox>'

    function ChunkReader.hasMagic(data)
        return string.sub(data, 1, #MAGIC) == MAGIC
    end
    function ChunkReader.printable(name)
        return (string.gsub(name, '[^%w_ %-]', function(char)
            return string.format('\\x%02X', string.byte(char))
        end))
    end

    local function issue(self, severity, category, message)
        table.insert(self.Issues, {
            Severity = severity,
            Category = category,
            Message = message,
        })
    end

    function ChunkReader.new(buf, limits)
        local length = buffer.len(buf)

        if length < HEADER_SIZE then
            Reader.raise('InvalidHeader', string.format(
[[not an RBXM file: %d bytes is too small for the %d byte header]], length, HEADER_SIZE))
        end

        local reader = Reader.new(buf, 0, length, 'file header', limits.MaxStringSize)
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
            Reader.raise('InvalidHeader', "not an RBXM file: bad magic number (expected '<roblox!')")
        end
        if reader:bytes(#SIGNATURE) ~= SIGNATURE then
            Reader.raise('InvalidHeader', 
[[invalid RBXM header: bad signature bytes (the file was probably corrupted or transferred in text mode)]])
        end

        local version = reader:u16('version')

        if version ~= 0 then
            Reader.raise('UnsupportedVersion', string.format('unsupported RBXM version %d (only version 0 is supported)', version))
        end

        local classCount = reader:i32('class count')
        local instanceCount = reader:i32('instance count')

        if classCount < 0 then
            Reader.raise('InvalidHeader', 'invalid RBXM header: negative class count ' .. classCount)
        end
        if instanceCount < 0 then
            Reader.raise('InvalidHeader', 'invalid RBXM header: negative instance count ' .. instanceCount)
        end
        if instanceCount > limits.MaxInstances then
            Reader.raise('LimitExceeded', string.format('header declares %d instances, which exceeds the limit of %d', instanceCount, limits.MaxInstances))
        end
        if classCount > limits.MaxChunks then
            Reader.raise('LimitExceeded', string.format(
[[header declares %d classes, which exceeds the chunk limit of %d]], classCount, limits.MaxChunks))
        end

        local reserved = reader:bytes(8, 'reserved header bytes')

        if reserved ~= string.rep('\0', 8) then
            issue(self, 'Warning', 'InvalidHeader', 'reserved header bytes are not zero')
        end

        self.Header = {
            Version = version,
            ClassCount = classCount,
            InstanceCount = instanceCount,
        }

        return self
    end
    function ChunkReader:next()
        if self._done then
            return nil
        end

        local reader, limits = self._reader, self._limits

        if reader:isAtEnd() then
            Reader.raise('Truncated', 'file ended before the END chunk (the file is truncated)')
        end

        self._count = self._count + 1

        if self._count > limits.MaxChunks then
            Reader.raise('LimitExceeded', string.format('file has more than %d chunks', limits.MaxChunks))
        end

        local offset = reader:position()

        if reader:remaining() < CHUNK_HEADER_SIZE then
            Reader.raise('Truncated', string.format(
[[truncated chunk header at offset %d (%d bytes remain, %d needed)]], offset, reader:remaining(), CHUNK_HEADER_SIZE))
        end

        local rawName = reader:bytes(4)
        local name = string.gsub(rawName, '\0+$', '')
        local shown = ChunkReader.printable(name)
        local compressedLength = reader:u32()
        local uncompressedLength = reader:u32()
        local reserved = reader:u32()

        if reserved ~= 0 then
            issue(self, 'Warning', 'InvalidChunk', string.format("chunk '%s' has a non-zero reserved field", shown))
        end
        if uncompressedLength > limits.MaxChunkSize then
            Reader.raise('LimitExceeded', string.format(
[[chunk '%s' declares %d bytes, which exceeds the chunk size limit of %d]], shown, uncompressedLength, limits.MaxChunkSize))
        end

        self._decompressed = self._decompressed + uncompressedLength

        if self._decompressed > limits.MaxDecompressedSize then
            Reader.raise('LimitExceeded', string.format(
[[chunks declare more than %d bytes in total after decompression]], limits.MaxDecompressedSize))
        end

        local stored = compressedLength == 0 and uncompressedLength or compressedLength

        if stored > reader:remaining() then
            Reader.raise('InvalidChunk', string.format(
[[invalid length in chunk '%s': it declares %d bytes of data but only %d remain in the file]], shown, stored, reader:remaining()))
        end

        local data, method

        if compressedLength == 0 then
            method = 'none'
            data = reader:slice(uncompressedLength, shown .. ' chunk')
        else
            if name == 'END' then
                Reader.raise('InvalidChunk', 'the END chunk must not be compressed')
            end

            local start = reader:absolutePosition()
            local isZstd = Compression.isZstd(reader:buffer(), start, compressedLength)
            local out, err, category = Compression.decompress(reader:buffer(), start, compressedLength, uncompressedLength)

            reader:skip(compressedLength)

            if not out then
                Reader.raise(category or 'Decompression', string.format("chunk '%s': %s", shown, err or 'decompression failed'))
            end

            method = isZstd and 'zstd' or 'lz4'
            data = Reader.new(out, 0, uncompressedLength, shown .. ' chunk', limits.MaxStringSize)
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

        if name == 'END' then
            self._done = true

            if data:bytes(data:length()) ~= END_MAGIC then
                Reader.raise('InvalidChunk', "the END chunk does not contain '</roblox>'")
            end
            if not reader:isAtEnd() then
                issue(self, 'Warning', 'TrailingData', string.format('%d byte(s) after the END chunk were ignored', reader:remaining()))
            end

            data:seek(0)
        end

        return chunk
    end

    return ChunkReader
end
defs['Binary/Compression'] = function(script, require)
    local Compression = {}
    local MAX_RATIO = 256
    local RATIO_SLACK = 64

    function Compression.isZstd(src, start, length)
        return length >= 4 and buffer.readu8(src, start) == 0x28 and buffer.readu8(src, start + 1) == 0xb5 and buffer.readu8(src, start + 2) == 0x2f and buffer.readu8(src, start + 3) == 0xfd
    end
    function Compression.lz4(src, start, length, expectedSize)
        if expectedSize > length * MAX_RATIO + RATIO_SLACK then
            return nil, string.format(
[[declared size %d is implausible for %d compressed bytes (LZ4 cannot expand that much)]], expectedSize, length)
        end

        local out = buffer.create(expectedSize)
        local ip, iend = start, start + length
        local op = 0

        while true do
            if ip >= iend then
                return nil, 'compressed data ended before the final literal sequence'
            end

            local token = buffer.readu8(src, ip)

            ip = ip + 1

            local literals = bit32.rshift(token, 4)

            if literals == 15 then
                repeat
                    if ip >= iend then
                        return nil, 'truncated literal length'
                    end

                    local extra = buffer.readu8(src, ip)

                    ip = ip + 1
                    literals = literals + extra

                    if literals > expectedSize then
                        return nil, 'literal length exceeds the declared size'
                    end
                until extra ~= 255
            end
            if literals > iend - ip then
                return nil, 'literal run extends past the end of the compressed data'
            end
            if literals > expectedSize - op then
                return nil, 'output exceeds the declared size'
            end
            if literals > 0 then
                buffer.copy(out, op, src, ip, literals)

                ip = ip + literals
                op = op + literals
            end
            if ip == iend then
                break
            end
            if iend - ip < 2 then
                return nil, 'truncated match offset'
            end

            local offset = buffer.readu16(src, ip)

            ip = ip + 2

            if offset == 0 then
                return nil, 'invalid match offset 0'
            end
            if offset > op then
                return nil, 'match offset points before the start of the output'
            end

            local matchLength = bit32.band(token, 15)

            if matchLength == 15 then
                repeat
                    if ip >= iend then
                        return nil, 'truncated match length'
                    end

                    local extra = buffer.readu8(src, ip)

                    ip = ip + 1
                    matchLength = matchLength + extra

                    if matchLength > expectedSize then
                        return nil, 'match length exceeds the declared size'
                    end
                until extra ~= 255
            end

            matchLength = matchLength + 4

            if matchLength > expectedSize - op then
                return nil, 'output exceeds the declared size'
            end

            local from = op - offset
            local remaining = matchLength

            while remaining > 0 do
                local piece = math.min(remaining, op - from)

                buffer.copy(out, op, out, from, piece)

                op = op + piece
                remaining = remaining - piece
            end
        end

        if op ~= expectedSize then
            return nil, string.format('size mismatch: declared %d bytes but the data expands to %d', expectedSize, op)
        end

        return out, nil
    end
    function Compression.decompress(src, start, length, expectedSize)
        if Compression.isZstd(src, start, length) then
            return nil, 
[[chunk is ZSTD compressed; only LZ4 is supported by this loader]], 'UnsupportedCompression'
        end

        local out, err = Compression.lz4(src, start, length, expectedSize)

        if not out then
            return nil, err, 'Decompression'
        end

        return out, nil, nil
    end

    return Compression
end
defs['Binary/Document'] = function(script, require)
    local Reader = require(script.Parent.Reader)
    local Parser = require(script.Parent.Parser)
    local TypeDecoder = require(script.Parent.TypeDecoder)
    local BinaryDocument = {}

    local function issue(issues, severity, category, message)
        table.insert(issues, {
            Severity = severity,
            Category = category,
            Message = message,
        })
    end
    local function materialize(item)
        local columns = rawget(item, '_columns')
        local index = rawget(item, '_index')

        if columns == nil then
            return {}
        end

        local list = table.create(#columns.Columns)

        for i, column in ipairs(columns.Columns)do
            local record

            if column.Broken then
                record = setmetatable({}, column.Meta)
            else
                local value = column.Values[index]
                local failure = column.Errors and column.Errors[index]

                if failure then
                    record = setmetatable({
                        Error = failure,
                        Category = 'InvalidValue',
                    }, column.Meta)
                elseif value == nil then
                    record = setmetatable({
                        Error = 'the decoder produced no value',
                    }, column.Meta)
                else
                    record = setmetatable({Value = value}, column.Meta)

                    if value == '' and column.IsString then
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
            if key == 'Properties' then
                local list = materialize(item)

                rawset(item, 'Properties', list)

                return list
            end

            return nil
        end,
    }

    local function build(raw, limits)
        local issues = raw.Issues
        local classes = {}

        for _, column in ipairs(raw.Columns)do
            local class = classes[column.ClassId]

            if class == nil then
                class = {Columns = {}}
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
                IsString = column.TypeId == 0x1,
                Meta = {__index = fields},
                Broken = column.Unsupported ~= nil or column.Error ~= nil,
            })
        end

        local byReferent = {}
        local idOf = {}
        local all = table.create(raw.TotalInstances)

        for _, classId in ipairs(raw.ClassOrder)do
            local class = raw.Classes[classId]
            local columns = classes[classId]

            for index, referent in ipairs(class.Referents)do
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
                    issue(issues, 'Error', 'InvalidReferent', string.format(
[[PRNT entry %d refers to unknown child referent %d (entry ignored)]], entry, childReferent))
                else
                    if hasParent[childReferent] then
                        issue(issues, 'Error', 'DuplicateParent', string.format(
[[%s has more than one parent entry; the earlier one was overridden]], child.Referent))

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
                            issue(issues, 'Error', 'MissingParent', string.format(
[[%s refers to unknown parent referent %d; it is treated as a root]], child.Referent, parentReferent))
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

        for _, item in ipairs(all)do
            if not hasParent[idOf[item] ] then
                table.insert(roots, item)

                if parents then
                    issue(issues, 'Error', 'MissingParent', string.format('%s has no PRNT entry; it is treated as a root', item.Referent))
                end
            end
        end

        local visited = 0
        local reachable = {}
        local stackItems, stackDepths = {}, {}
        local top = 0

        for i = #roots, 1, -1 do
            top = top + 1
            stackItems[top], stackDepths[top] = roots[i], 1
        end

        while top > 0 do
            local item, depth = stackItems[top], stackDepths[top]

            stackItems[top], stackDepths[top] = nil, nil
            top = top - 1
            visited = visited + 1
            reachable[item] = true

            if depth > limits.MaxDepth then
                Reader.raise('LimitExceeded', string.format('instance hierarchy is deeper than %d levels', limits.MaxDepth))
            end

            local children = item.Children

            for i = #children, 1, -1 do
                top = top + 1
                stackItems[top], stackDepths[top] = children[i], depth + 1
            end
        end

        if visited < #all then
            local firstLost

            for _, item in ipairs(all)do
                if not reachable[item] then
                    firstLost = item

                    break
                end
            end

            issue(issues, 'Error', 'HierarchyCycle', string.format(
[[%d instance(s) form a parent cycle and cannot be reached from any root; they were not loaded (first: %s)]], #all - visited, firstLost and firstLost.Referent or '?'))
        end

        local sharedValues = {}

        if raw.SharedStrings then
            for index, value in ipairs(raw.SharedStrings)do
                sharedValues[tostring(index - 1)] = value
            end
        end

        return {
            Format = 'binary',
            Version = tostring(raw.Header.Version),
            Items = roots,
            ItemCount = #all,
            SharedStrings = {
                Values = sharedValues,
                Errors = {},
            },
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
defs['Binary/Parser'] = function(script, require)
    local Reader = require(script.Parent.Reader)
    local ChunkReader = require(script.Parent.ChunkReader)
    local TypeDecoder = require(script.Parent.TypeDecoder)
    local Parser = {}

    local function addIssue(raw, severity, category, message)
        table.insert(raw.Issues, {
            Severity = severity,
            Category = category,
            Message = message,
        })
    end
    local function warnTrailing(raw, chunk, reader)
        if not reader:isAtEnd() then
            addIssue(raw, 'Warning', 'TrailingData', string.format('%s chunk has %d unread trailing byte(s)', chunk.Name, reader:remaining()))
        end
    end
    local function recoverable(raw, chunk, decode)
        local ok, err = pcall(decode)

        if ok then
            return
        end
        if Reader.isError(err) then
            addIssue(raw, 'Error', 'MalformedChunk', string.format('%s chunk is malformed and was ignored: %s', chunk.Name, err.Message))

            return
        end

        error(err, 0)
    end
    local function decodeMeta(raw, chunk)
        if raw.Metadata ~= nil then
            addIssue(raw, 'Error', 'DuplicateChunk', 
[[file has more than one META chunk; the later one was ignored]])

            return
        end

        recoverable(raw, chunk, function()
            local reader = chunk.Data
            local count = reader:u32('entry count')

            reader:need(count * 8, 'entries')

            local entries, map = {}, {}

            for i = 1, count do
                local key = reader:string('metadata key')
                local value = reader:string('metadata value')

                entries[i] = {
                    Key = key,
                    Value = value,
                }
                map[key] = value
            end

            warnTrailing(raw, chunk, reader)

            raw.Metadata = {
                Entries = entries,
                Map = map,
            }
        end)
    end
    local function decodeSharedStrings(raw, chunk)
        if raw.SharedStrings ~= nil then
            addIssue(raw, 'Error', 'DuplicateChunk', 
[[file has more than one SSTR chunk; the later one was ignored]])

            return
        end

        recoverable(raw, chunk, function()
            local reader = chunk.Data
            local version = reader:u32('version')

            if version ~= 0 then
                Reader.raise('UnsupportedVersion', string.format('unsupported SSTR version %d', version))
            end

            local count = reader:u32('string count')

            reader:need(count * 20, 'shared strings')

            local strings = table.create(count)

            for i = 1, count do
                reader:skip(16, 'shared string hash')

                strings[i] = reader:string('shared string')
            end

            warnTrailing(raw, chunk, reader)

            raw.SharedStrings = strings
        end)
    end
    local function decodeInstances(raw, chunk, limits)
        local reader = chunk.Data
        local classId = reader:u32('class ID')
        local className = reader:string('class name')
        local format = reader:u8('object format')
        local count = reader:u32('instance count')

        if raw.Classes[classId] ~= nil then
            Reader.raise('InvalidClassId', string.format('INST chunk redefines class ID %d (%s)', classId, className))
        end
        if format ~= 0 and format ~= 1 then
            Reader.raise('InvalidChunk', string.format('INST chunk for %s has unknown object format %d', className, format))
        end

        raw.TotalInstances = raw.TotalInstances + count

        if raw.TotalInstances > limits.MaxInstances then
            Reader.raise('LimitExceeded', string.format('file defines more than %d instances', limits.MaxInstances))
        end

        local referents = reader:referents(count, 'referents of ' .. className)
        local isService = format == 1

        if isService then
            reader:need(count, 'service markers')

            for _ = 1, count do
                if reader:u8() > 1 then
                    addIssue(raw, 'Warning', 'InvalidChunk', string.format('INST chunk for %s has an invalid service marker', className))

                    break
                end
            end
        end

        warnTrailing(raw, chunk, reader)

        for _, referent in ipairs(referents)do
            if referent < 0 then
                Reader.raise('InvalidReferent', string.format('INST chunk for %s defines invalid referent %d', className, referent))
            end
            if raw.Seen[referent] then
                Reader.raise('DuplicateReferent', string.format('referent %d is defined more than once (class %s)', referent, className))
            end

            raw.Seen[referent] = true
        end

        raw.Classes[classId] = {
            Id = classId,
            Name = className,
            IsService = isService,
            Referents = referents,
            Count = count,
        }

        table.insert(raw.ClassOrder, classId)
    end
    local function decodeProperty(raw, chunk, limits, registry)
        local reader = chunk.Data
        local classId = reader:u32('class ID')
        local class = raw.Classes[classId]

        if class == nil then
            addIssue(raw, 'Error', 'InvalidClassId', string.format(
[[PROP chunk refers to class ID %d, which no INST chunk defines (chunk ignored)]], classId))

            return
        end

        local name = reader:string('property name')
        local typeId = reader:u8('property type')
        local key = tostring(classId) .. '\0' .. name

        if raw.ColumnIndex[key] then
            addIssue(raw, 'Error', 'DuplicateProperty', string.format(
[[class %s has more than one PROP chunk for '%s'; the later one was ignored]], class.Name, name))

            return
        end

        raw.ColumnIndex[key] = true
        raw.TotalProperties = raw.TotalProperties + class.Count

        if raw.TotalProperties > limits.MaxProperties then
            Reader.raise('LimitExceeded', string.format('file defines more than %d property values', limits.MaxProperties))
        end

        local entry = registry:get(typeId)
        local column = {
            ClassId = classId,
            Name = name,
            TypeId = typeId,
            TypeName = entry and entry.Name or nil,
        }

        if entry == nil then
            column.Unsupported = string.format('unknown binary property type %s', TypeDecoder.hex(typeId))
            column.Category = 'UnknownPropertyType'
        elseif entry.Decode == nil then
            column.Unsupported = entry.Unsupported
            column.Category = 'UnsupportedType'
        else
            local ok, values, errors = pcall(entry.Decode, reader, class.Count)

            if ok then
                column.Values = values
                column.Errors = errors

                if not reader:isAtEnd() then
                    addIssue(raw, 'Warning', 'TrailingData', string.format('PROP %s.%s has %d unread trailing byte(s)', class.Name, name, reader:remaining()))
                end
            elseif Reader.isError(values) then
                column.Error = string.format('malformed %s payload: %s', entry.Name, values.Message)
                column.Category = values.Category
            else
                error(values, 0)
            end
        end

        table.insert(raw.Columns, column)
    end
    local function decodeParents(raw, chunk)
        if raw.Parents ~= nil then
            addIssue(raw, 'Error', 'DuplicateChunk', 
[[file has more than one PRNT chunk; the later one was ignored]])

            return
        end

        local reader = chunk.Data
        local version = reader:u8('version')

        if version ~= 0 then
            Reader.raise('UnsupportedVersion', string.format('unsupported PRNT version %d', version))
        end

        local count = reader:u32('entry count')
        local children = reader:referents(count, 'child referents')
        local parents = reader:referents(count, 'parent referents')

        warnTrailing(raw, chunk, reader)

        raw.Parents = {
            Children = children,
            Parents = parents,
        }
    end
    local function parse(data, limits, registry)
        if type(data) ~= 'string' then
            Reader.raise('InvalidInput', 'RBXM data must be a string, got ' .. type(data))
        end
        if #data > limits.MaxInputSize then
            Reader.raise('LimitExceeded', string.format('input is %d bytes, which exceeds the limit of %d', #data, limits.MaxInputSize))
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

            if name == 'META' then
                decodeMeta(raw, chunk)
            elseif name == 'SSTR' then
                decodeSharedStrings(raw, chunk)
            elseif name == 'INST' then
                decodeInstances(raw, chunk, limits)
            elseif name == 'PROP' then
                decodeProperty(raw, chunk, limits, registry)
            elseif name == 'PRNT' then
                decodeParents(raw, chunk)
            elseif name == 'END' then
            else
                local shown = ChunkReader.printable(name)

                table.insert(raw.UnknownChunks, shown)

                if name == 'SIGN' then
                    addIssue(raw, 'Warning', 'UnsupportedChunk', 'SIGN chunk (script signatures) is ignored')
                else
                    addIssue(raw, 'Warning', 'UnsupportedChunk', string.format("unknown chunk '%s' (%d bytes) was skipped", shown, chunk.UncompressedLength))
                end
            end

            chunk = chunks:next()
        end

        if #raw.ClassOrder ~= raw.Header.ClassCount then
            addIssue(raw, 'Error', 'HeaderMismatch', string.format('header declares %d classes but the file defines %d', raw.Header.ClassCount, #raw.ClassOrder))
        end
        if raw.TotalInstances ~= raw.Header.InstanceCount then
            addIssue(raw, 'Error', 'HeaderMismatch', string.format('header declares %d instances but the file defines %d', raw.Header.InstanceCount, raw.TotalInstances))
        end
        if raw.Parents == nil and raw.TotalInstances > 0 then
            addIssue(raw, 'Error', 'MissingChunk', 'file has no PRNT chunk; every instance is treated as a root')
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
defs['Binary/Reader'] = function(script, require)
    local Reader = {}

    Reader.__index = Reader

    local ERROR_MARK = '__zLoaderBinaryError'
    local ErrorMT = {}

    ErrorMT.__index = ErrorMT
    ErrorMT.__tostring = function(self)
        return self.Message
    end

    function Reader.newError(category, message)
        return setmetatable({
            [ERROR_MARK] = true,
            Category = category,
            Message = message,
        }, ErrorMT)
    end
    function Reader.isError(value)
        return type(value) == 'table' and rawget(value, ERROR_MARK) == true
    end
    function Reader.raise(category, message)
        error(Reader.newError(category, message), 0)
    end

    local scratch = buffer.create(8)

    function Reader.new(buf, start, limit, label, maxString)
        local first = start or 0
        local last = limit or buffer.len(buf)

        assert(first >= 0 and last <= buffer.len(buf) and first <= last, 'invalid reader bounds')

        return setmetatable({
            _buf = buf,
            _start = first,
            _pos = first,
            _limit = last,
            _label = label or 'data',
            _maxString = maxString or math.huge,
        }, Reader)
    end
    function Reader.fromString(data, label, maxString)
        return Reader.new(buffer.fromstring(data), nil, nil, label, maxString)
    end
    function Reader:label()
        return self._label
    end
    function Reader:position()
        return self._pos - self._start
    end
    function Reader:length()
        return self._limit - self._start
    end
    function Reader:remaining()
        return self._limit - self._pos
    end
    function Reader:isAtEnd()
        return self._pos >= self._limit
    end
    function Reader:buffer()
        return self._buf
    end
    function Reader:absolutePosition()
        return self._pos
    end

    local function truncated(self, needed, what)
        Reader.raise('Truncated', string.format(
[[%s: unexpected end of data%s (needed %d byte%s at offset %d, %d remaining)]], self._label, what and (' while reading ' .. what) or '', needed, needed == 1 and '' or 's', self._pos - self._start, self._limit - self._pos))
    end

    function Reader:need(count, what)
        if count < 0 or count ~= count or count > self._limit - self._pos then
            truncated(self, count, what)
        end
    end
    function Reader:skip(count, what)
        self:need(count, what)

        self._pos = self._pos + count
    end
    function Reader:seek(position)
        if position < 0 or position > self:length() then
            Reader.raise('Truncated', string.format('%s: cannot seek to offset %d (length %d)', self._label, position, self:length()))
        end

        self._pos = self._start + position
    end
    function Reader:u8(what)
        if self._pos >= self._limit then
            truncated(self, 1, what)
        end

        local value = buffer.readu8(self._buf, self._pos)

        self._pos = self._pos + 1

        return value
    end
    function Reader:u16(what)
        self:need(2, what)

        local value = buffer.readu16(self._buf, self._pos)

        self._pos = self._pos + 2

        return value
    end
    function Reader:i16(what)
        self:need(2, what)

        local value = buffer.readi16(self._buf, self._pos)

        self._pos = self._pos + 2

        return value
    end
    function Reader:u32(what)
        self:need(4, what)

        local value = buffer.readu32(self._buf, self._pos)

        self._pos = self._pos + 4

        return value
    end
    function Reader:i32(what)
        self:need(4, what)

        local value = buffer.readi32(self._buf, self._pos)

        self._pos = self._pos + 4

        return value
    end
    function Reader:f32(what)
        self:need(4, what)

        local value = buffer.readf32(self._buf, self._pos)

        self._pos = self._pos + 4

        return value
    end
    function Reader:f64(what)
        self:need(8, what)

        local value = buffer.readf64(self._buf, self._pos)

        self._pos = self._pos + 8

        return value
    end
    function Reader:bytes(count, what)
        self:need(count, what)

        local value = buffer.readstring(self._buf, self._pos, count)

        self._pos = self._pos + count

        return value
    end
    function Reader:string(what)
        local length = self:u32(what and (what .. ' length') or 'string length')

        if length > self._maxString then
            Reader.raise('LimitExceeded', string.format('%s: string of %d bytes exceeds the limit of %d bytes', self._label, length, self._maxString))
        end

        return self:bytes(length, what or 'string')
    end
    function Reader:slice(count, label)
        self:need(count, 'slice')

        local view = Reader.new(self._buf, self._pos, self._pos + count, label or self._label, self._maxString)

        self._pos = self._pos + count

        return view
    end

    local function interleaved(self, count, width, what)
        local total = count * width

        self:need(total, what)

        local base = self._pos

        self._pos = base + total

        return base
    end

    function Reader:interleavedU32(count, what)
        local base = interleaved(self, count, 4, what)
        local buf = self._buf
        local out = table.create(count)

        for i = 0, count - 1 do
            out[i + 1] = buffer.readu8(buf, base + i) * 16777216 + buffer.readu8(buf, base + count + i) * 65536 + buffer.readu8(buf, base + 2 * count + i) * 256 + buffer.readu8(buf, base + 3 * count + i)
        end

        return out
    end
    function Reader:interleavedI32(count, what)
        local base = interleaved(self, count, 4, what)
        local buf = self._buf
        local out = table.create(count)

        for i = 0, count - 1 do
            local v = buffer.readu8(buf, base + i) * 16777216 + buffer.readu8(buf, base + count + i) * 65536 + buffer.readu8(buf, base + 2 * count + i) * 256 + buffer.readu8(buf, base + 3 * count + i)
            local half = bit32.rshift(v, 1)

            out[i + 1] = (v % 2 == 1) and (-half - 1) or half
        end

        return out
    end
    function Reader:referents(count, what)
        local values = self:interleavedI32(count, what or 'referents')
        local last = 0

        for i = 1, count do
            last = last + values[i]
            values[i] = last
        end

        return values
    end
    function Reader:interleavedF32(count, what)
        local base = interleaved(self, count, 4, what)
        local buf = self._buf
        local out = table.create(count)

        for i = 0, count - 1 do
            local v = buffer.readu8(buf, base + i) * 16777216 + buffer.readu8(buf, base + count + i) * 65536 + buffer.readu8(buf, base + 2 * count + i) * 256 + buffer.readu8(buf, base + 3 * count + i)

            buffer.writeu32(scratch, 0, bit32.bor(bit32.rshift(v, 1), bit32.lshift(bit32.band(v, 1), 31)))

            out[i + 1] = buffer.readf32(scratch, 0)
        end

        return out
    end

    local TWO_POW_53 = 9007199254740992

    function Reader:interleavedI64(count, what)
        local base = interleaved(self, count, 8, what)
        local buf = self._buf
        local out = table.create(count)
        local errors = nil

        for i = 0, count - 1 do
            local hi = buffer.readu8(buf, base + i) * 16777216 + buffer.readu8(buf, base + count + i) * 65536 + buffer.readu8(buf, base + 2 * count + i) * 256 + buffer.readu8(buf, base + 3 * count + i)
            local lo = buffer.readu8(buf, base + 4 * count + i) * 16777216 + buffer.readu8(buf, base + 5 * count + i) * 65536 + buffer.readu8(buf, base + 6 * count + i) * 256 + buffer.readu8(buf, base + 7 * count + i)
            local odd = lo % 2 == 1
            local hiHalf = bit32.rshift(hi, 1)
            local loHalf = bit32.bor(bit32.rshift(lo, 1), bit32.lshift(bit32.band(hi, 1), 31))
            local half = hiHalf * 4294967296 + loHalf

            if half >= TWO_POW_53 then
                errors = errors or {}
                errors[i + 1] = 
[[64-bit integer is outside the range (+/-2^53) that Luau numbers represent exactly]]
            else
                out[i + 1] = odd and (-half - 1) or half
            end
        end

        return out, errors
    end

    return Reader
end
defs['Binary/TypeDecoder'] = function(script, require)
    local Reader = require(script.Parent.Reader)
    local Values = require(script.Parent.Parent.Serialization.Values)
    local EnumParser = require(script.Parent.Parent.Serialization.EnumParser)
    local TypeRegistry = require(script.Parent.Parent.Properties.TypeRegistry)
    local TypeDecoder = {}

    function TypeDecoder.referentName(referent)
        if referent == -1 then
            return 'null'
        end

        return 'RBX' .. tostring(referent)
    end
    function TypeDecoder.hex(id)
        return string.format('0x%02X', id)
    end

    local Registry = {}

    Registry.__index = Registry

    function TypeDecoder.newRegistry()
        return setmetatable({_entries = {}}, Registry)
    end
    function Registry:register(id, name, decode, overwrite)
        assert(type(id) == 'number' and id >= 0 and id <= 255 and id == math.floor(id), 'type ID must be an integer 0-255')
        assert(type(name) == 'string' and name ~= '', 'type name must be a non-empty string')
        assert(type(decode) == 'function', 'decoder must be a function')

        if self._entries[id] and not overwrite then
            error((
[[a decoder for type %s is already registered (pass overwrite = true to replace it)]]):format(TypeDecoder.hex(id)), 2)
        end

        self._entries[id] = {
            Id = id,
            Name = name,
            Decode = decode,
        }
    end
    function Registry:registerUnsupported(id, name, reason, overwrite)
        if self._entries[id] and not overwrite then
            error((
[[a decoder for type %s is already registered (pass overwrite = true to replace it)]]):format(TypeDecoder.hex(id)), 2)
        end

        self._entries[id] = {
            Id = id,
            Name = name,
            Unsupported = ("binary type '%s' (%s) is recognised but not decoded: %s"):format(name, TypeDecoder.hex(id), reason),
        }
    end
    function Registry:unregister(id)
        self._entries[id] = nil
    end
    function Registry:get(id)
        return self._entries[id]
    end
    function Registry:list()
        local ids = {}

        for id in pairs(self._entries)do
            table.insert(ids, id)
        end

        table.sort(ids)

        return ids
    end

    local function setError(errors, index, message)
        errors = errors or {}
        errors[index] = message

        return errors
    end
    local function collect(count, build)
        local values = table.create(count)
        local errors = nil

        for i = 1, count do
            local value, message = build(i)

            if value == nil then
                errors = setError(errors, i, message or 'malformed value')
            else
                values[i] = value
            end
        end

        return values, errors
    end
    local function decodeBools(reader, count)
        reader:need(count, 'bool values')

        local values = table.create(count)
        local errors = nil

        for i = 1, count do
            local byte = reader:u8()

            if byte == 0 then
                values[i] = false
            elseif byte == 1 then
                values[i] = true
            else
                errors = setError(errors, i, string.format('bool must be 0 or 1, got %d', byte))
            end
        end

        return values, errors
    end

    local CFRAME_ROTATIONS = {
        [0x2] = {
            1,
            0,
            0,
            0,
            1,
            0,
            0,
            0,
            1,
        },
        [0x3] = {
            1,
            0,
            0,
            0,
            0,
            -1,
            0,
            1,
            0,
        },
        [0x5] = {
            1,
            0,
            0,
            0,
            -1,
            0,
            0,
            0,
            -1,
        },
        [0x6] = {
            1,
            0,
            0,
            0,
            0,
            1,
            0,
            -1,
            0,
        },
        [0x7] = {
            0,
            1,
            0,
            1,
            0,
            0,
            0,
            0,
            -1,
        },
        [0x9] = {
            0,
            0,
            1,
            1,
            0,
            0,
            0,
            1,
            0,
        },
        [0xa] = {
            0,
            -1,
            0,
            1,
            0,
            0,
            0,
            0,
            1,
        },
        [0xc] = {
            0,
            0,
            -1,
            1,
            0,
            0,
            0,
            -1,
            0,
        },
        [0xd] = {
            0,
            1,
            0,
            0,
            0,
            1,
            1,
            0,
            0,
        },
        [0xe] = {
            0,
            0,
            -1,
            0,
            1,
            0,
            1,
            0,
            0,
        },
        [0x10] = {
            0,
            -1,
            0,
            0,
            0,
            -1,
            1,
            0,
            0,
        },
        [0x11] = {
            0,
            0,
            1,
            0,
            -1,
            0,
            1,
            0,
            0,
        },
        [0x14] = {
            -1,
            0,
            0,
            0,
            1,
            0,
            0,
            0,
            -1,
        },
        [0x15] = {
            -1,
            0,
            0,
            0,
            0,
            1,
            0,
            1,
            0,
        },
        [0x17] = {
            -1,
            0,
            0,
            0,
            -1,
            0,
            0,
            0,
            1,
        },
        [0x18] = {
            -1,
            0,
            0,
            0,
            0,
            -1,
            0,
            -1,
            0,
        },
        [0x19] = {
            0,
            1,
            0,
            -1,
            0,
            0,
            0,
            0,
            1,
        },
        [0x1b] = {
            0,
            0,
            -1,
            -1,
            0,
            0,
            0,
            1,
            0,
        },
        [0x1c] = {
            0,
            -1,
            0,
            -1,
            0,
            0,
            0,
            0,
            -1,
        },
        [0x1e] = {
            0,
            0,
            1,
            -1,
            0,
            0,
            0,
            -1,
            0,
        },
        [0x1f] = {
            0,
            1,
            0,
            0,
            0,
            -1,
            -1,
            0,
            0,
        },
        [0x20] = {
            0,
            0,
            1,
            0,
            1,
            0,
            -1,
            0,
            0,
        },
        [0x22] = {
            0,
            -1,
            0,
            0,
            0,
            1,
            -1,
            0,
            0,
        },
        [0x23] = {
            0,
            0,
            -1,
            0,
            -1,
            0,
            -1,
            0,
            0,
        },
    }

    local function decodeCFrames(reader, count)
        local rotations = table.create(count)
        local errors = nil

        reader:need(count, 'CFrame rotation ids')

        for i = 1, count do
            local id = reader:u8('CFrame rotation id')

            if id == 0 then
                reader:need(36, 'CFrame orientation')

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
                    errors = setError(errors, i, string.format('unknown CFrame rotation id %s', TypeDecoder.hex(id)))
                end
            end
        end

        local xs = reader:interleavedF32(count, 'CFrame X positions')
        local ys = reader:interleavedF32(count, 'CFrame Y positions')
        local zs = reader:interleavedF32(count, 'CFrame Z positions')
        local values = table.create(count)

        for i = 1, count do
            local m = rotations[i]

            if m then
                local value, message = Values.cframeFromNumbers(xs[i], ys[i], zs[i], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8], m[9])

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

        registry:register(0x1, 'String', function(reader, count)
            reader:need(count * 4, 'string values')

            local values = table.create(count)

            for i = 1, count do
                values[i] = reader:string('string value')
            end

            return values
        end)
        registry:register(0x2, 'bool', decodeBools)
        registry:register(0x3, 'int', function(reader, count)
            return reader:interleavedI32(count, 'int values')
        end)
        registry:register(0x4, 'float', function(reader, count)
            return reader:interleavedF32(count, 'float values')
        end)
        registry:register(0x5, 'double', function(reader, count)
            reader:need(count * 8, 'double values')

            local values = table.create(count)

            for i = 1, count do
                values[i] = reader:f64()
            end

            return values
        end)
        registry:register(0x6, 'UDim', function(reader, count)
            local scale = reader:interleavedF32(count, 'UDim scales')
            local offset = reader:interleavedI32(count, 'UDim offsets')
            local values = table.create(count)

            for i = 1, count do
                values[i] = UDim.new(scale[i], offset[i])
            end

            return values
        end)
        registry:register(0x7, 'UDim2', function(reader, count)
            local xs = reader:interleavedF32(count, 'UDim2 X scales')
            local ys = reader:interleavedF32(count, 'UDim2 Y scales')
            local xo = reader:interleavedI32(count, 'UDim2 X offsets')
            local yo = reader:interleavedI32(count, 'UDim2 Y offsets')
            local values = table.create(count)

            for i = 1, count do
                values[i] = UDim2.new(xs[i], xo[i], ys[i], yo[i])
            end

            return values
        end)
        registry:register(0x8, 'Ray', function(reader, count)
            reader:need(count * 24, 'Ray values')

            return collect(count, function()
                local ox, oy, oz = reader:f32(), reader:f32(), reader:f32()
                local dx, dy, dz = reader:f32(), reader:f32(), reader:f32()

                return Ray.new(Vector3.new(ox, oy, oz), Vector3.new(dx, dy, dz))
            end)
        end)
        registry:register(0x9, 'Faces', function(reader, count)
            reader:need(count, 'Faces values')

            return collect(count, function()
                return Values.faces(bit32.band(reader:u8(), 0x3f))
            end)
        end)
        registry:register(0xa, 'Axes', function(reader, count)
            reader:need(count, 'Axes values')

            return collect(count, function()
                return Values.axes(bit32.band(reader:u8(), 0x7))
            end)
        end)
        registry:register(0xb, 'BrickColor', function(reader, count)
            local numbers = reader:interleavedU32(count, 'BrickColor values')

            return collect(count, function(i)
                return Values.brickColor(numbers[i])
            end)
        end)
        registry:register(0xc, 'Color3', function(reader, count)
            local r = reader:interleavedF32(count, 'Color3 R')
            local g = reader:interleavedF32(count, 'Color3 G')
            local b = reader:interleavedF32(count, 'Color3 B')
            local values = table.create(count)

            for i = 1, count do
                values[i] = Color3.new(r[i], g[i], b[i])
            end

            return values
        end)
        registry:register(0xd, 'Vector2', function(reader, count)
            local x = reader:interleavedF32(count, 'Vector2 X')
            local y = reader:interleavedF32(count, 'Vector2 Y')
            local values = table.create(count)

            for i = 1, count do
                values[i] = Vector2.new(x[i], y[i])
            end

            return values
        end)
        registry:register(0xe, 'Vector3', function(reader, count)
            local x = reader:interleavedF32(count, 'Vector3 X')
            local y = reader:interleavedF32(count, 'Vector3 Y')
            local z = reader:interleavedF32(count, 'Vector3 Z')
            local values = table.create(count)

            for i = 1, count do
                values[i] = Vector3.new(x[i], y[i], z[i])
            end

            return values
        end)
        registry:register(0x10, 'CFrame', decodeCFrames)
        registry:register(0x12, 'token', function(reader, count)
            local numbers = reader:interleavedU32(count, 'Enum values')
            local values = table.create(count)

            for i = 1, count do
                values[i] = Values.token(numbers[i])
            end

            return values
        end)
        registry:register(0x13, 'Ref', function(reader, count)
            local referents = reader:referents(count, 'Referent values')
            local values = table.create(count)

            for i = 1, count do
                values[i] = Values.reference(TypeDecoder.referentName(referents[i]))
            end

            return values
        end)
        registry:register(0x14, 'Vector3int16', function(reader, count)
            reader:need(count * 6, 'Vector3int16 values')

            return collect(count, function()
                return Values.vector3int16(reader:i16(), reader:i16(), reader:i16())
            end)
        end)
        registry:register(0x15, 'NumberSequence', function(reader, count)
            local values = table.create(count)
            local errors = nil

            for i = 1, count do
                local keypoints = reader:u32('NumberSequence keypoint count')

                reader:need(keypoints * 12, 'NumberSequence keypoints')

                local rows = table.create(keypoints)

                for k = 1, keypoints do
                    rows[k] = {
                        reader:f32(),
                        reader:f32(),
                        reader:f32(),
                    }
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
        registry:register(0x16, 'ColorSequence', function(reader, count)
            local values = table.create(count)
            local errors = nil

            for i = 1, count do
                local keypoints = reader:u32('ColorSequence keypoint count')

                reader:need(keypoints * 20, 'ColorSequence keypoints')

                local rows = table.create(keypoints)

                for k = 1, keypoints do
                    local time, r, g, b = reader:f32(), reader:f32(), reader:f32(), reader:f32()

                    reader:f32()

                    rows[k] = {
                        time,
                        r,
                        g,
                        b,
                    }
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
        registry:register(0x17, 'NumberRange', function(reader, count)
            reader:need(count * 8, 'NumberRange values')

            return collect(count, function()
                return Values.numberRange(reader:f32(), reader:f32())
            end)
        end)
        registry:register(0x18, 'Rect', function(reader, count)
            local minX = reader:interleavedF32(count, 'Rect Min.X')
            local minY = reader:interleavedF32(count, 'Rect Min.Y')
            local maxX = reader:interleavedF32(count, 'Rect Max.X')
            local maxY = reader:interleavedF32(count, 'Rect Max.Y')

            return collect(count, function(i)
                return Rect.new(minX[i], minY[i], maxX[i], maxY[i])
            end)
        end)
        registry:register(0x19, 'PhysicalProperties', function(reader, count)
            local values = table.create(count)
            local errors = nil

            for i = 1, count do
                local flags = reader:u8('PhysicalProperties flags')

                if bit32.band(flags, 1) == 0 then
                    values[i] = TypeRegistry.NoValue
                else
                    local acoustic = bit32.band(flags, 2) ~= 0

                    reader:need(acoustic and 24 or 20, 'custom physical properties')

                    local density, friction, elasticity = reader:f32(), reader:f32(), reader:f32()
                    local frictionWeight, elasticityWeight = reader:f32(), reader:f32()
                    local absorption = acoustic and reader:f32() or nil
                    local value, message = Values.physicalProperties(density, friction, elasticity, frictionWeight, elasticityWeight, absorption)

                    if value == nil then
                        errors = setError(errors, i, message)
                    else
                        values[i] = value
                    end
                end
            end

            return values, errors
        end)
        registry:register(0x1a, 'Color3uint8', function(reader, count)
            reader:need(count * 3, 'Color3uint8 values')

            local r = reader:bytes(count)
            local g = reader:bytes(count)
            local b = reader:bytes(count)

            return collect(count, function(i)
                return Values.color3Bytes(string.byte(r, i), string.byte(g, i), string.byte(b, i))
            end)
        end)
        registry:register(0x1b, 'int64', function(reader, count)
            return reader:interleavedI64(count, 'int64 values')
        end)
        registry:register(0x1c, 'SharedString', function(reader, count)
            local indices = reader:interleavedU32(count, 'SharedString indices')
            local values = table.create(count)

            for i = 1, count do
                values[i] = Values.sharedString(tostring(indices[i]))
            end

            return values
        end)
        registry:registerUnsupported(0x1d, 'Bytecode', 
[[precompiled Luau bytecode is never interpreted or loaded (unsigned bytecode is unsafe)]])
        registry:register(0x1e, 'OptionalCoordinateFrame', function(
            reader,
            count
        )
            local inner = reader:u8('OptionalCoordinateFrame inner type')

            if inner ~= 0x10 then
                Reader.raise('InvalidValue', string.format(
[[OptionalCoordinateFrame must embed a CFrame column (0x10), found %s]], TypeDecoder.hex(inner)))
            end

            local frames, frameErrors = decodeCFrames(reader, count)
            local flagType = reader:u8('OptionalCoordinateFrame flag type')

            if flagType ~= 0x2 then
                Reader.raise('InvalidValue', string.format(
[[OptionalCoordinateFrame must end with a bool column (0x02), found %s]], TypeDecoder.hex(flagType)))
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
                        errors = setError(errors, i, frameErrors and frameErrors[i] or 'malformed CFrame')
                    end
                else
                    values[i] = TypeRegistry.NoValue
                end
            end

            return values, errors
        end)
        registry:registerUnsupported(0x1f, 'UniqueId', 'engine-assigned identifiers are not assignable from scripts')
        registry:register(0x20, 'Font', function(reader, count)
            local values = table.create(count)
            local errors = nil

            for i = 1, count do
                local family = reader:string('Font family')
                local weightNumber = reader:u16('Font weight')
                local styleNumber = reader:u8('Font style')

                reader:string('Font cached face ID')

                local weight, werr = EnumParser.fromEnum(Enum.FontWeight, weightNumber)
                local style, serr = EnumParser.fromEnum(Enum.FontStyle, styleNumber)

                if not weight then
                    errors = setError(errors, i, 'Weight: ' .. tostring(werr))
                elseif not style then
                    errors = setError(errors, i, 'Style: ' .. tostring(serr))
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
        registry:register(0x21, 'SecurityCapabilities', function(reader, count)
            return reader:interleavedI64(count, 'SecurityCapabilities values')
        end)
        registry:register(0x22, 'Content', function(reader, count)
            local kinds = reader:interleavedI32(count, 'Content source types')
            local uriCount = reader:u32('Content URI count')

            reader:need(uriCount * 4, 'Content URIs')

            local uris = table.create(uriCount)

            for i = 1, uriCount do
                uris[i] = reader:string('Content URI')
            end

            local objectCount = reader:u32('Content object count')

            reader:referents(objectCount, 'Content object referents')

            local externalCount = reader:u32('Content external object count')

            reader:skip(externalCount * 4, 'Content external object referents')

            local uriIndex = 0
            local values = table.create(count)
            local errors = nil

            for i = 1, count do
                local kind = kinds[i]

                if kind == 0 then
                    values[i] = Values.content({
                        Kind = 'None',
                    })
                elseif kind == 1 then
                    uriIndex = uriIndex + 1

                    local uri = uris[uriIndex]

                    if uri == nil then
                        errors = setError(errors, i, 
[[Content value refers to a URI that is not present in the chunk]])
                    elseif uri == '' then
                        values[i] = Values.content({
                            Kind = 'None',
                        })
                    else
                        values[i] = Values.content({
                            Kind = 'Uri',
                            Uri = uri,
                        })
                    end
                elseif kind == 2 then
                    errors = setError(errors, i, 
[[Content.fromObject references are not supported (object-backed content cannot be reconstructed)]])
                else
                    errors = setError(errors, i, string.format('unknown Content source type %d', kind))
                end
            end

            return values, errors
        end)
        registry:registerUnsupported(0x23, 'AssetContentMap', 
[[voxel/bundle content maps are opaque and cannot be assigned from scripts]])

        return registry
    end

    return TypeDecoder
end
defs['Core/Context'] = function(script, require)
    local Diagnostics = require(script.Parent.Parent.Utilities.Diagnostics)
    local ReferenceResolver = require(script.Parent.ReferenceResolver)
    local PropertyParser = require(script.Parent.Parent.Serialization.PropertyParser)
    local Limits = require(script.Parent.Parent.Utilities.Limits)
    local Context = {}

    Context.__index = Context

    local DEFAULT_WAIT_INTERVAL = 10000

    local function normalise(options)
        options = options or {}

        if type(options) ~= 'table' then
            error('[zLoader] options must be a table or nil', 3)
        end

        local function check(key, expected)
            local value = options[key]

            if value ~= nil and type(value) ~= expected then
                error(("[zLoader] option '%s' must be a %s, got %s"):format(key, expected, type(value)), 3)
            end
        end

        check('Debug', 'boolean')
        check('Strict', 'boolean')
        check('WaitInterval', 'number')
        check('ScriptBuilder', 'function')
        check('Services', 'table')
        check('Registry', 'table')
        check('BinaryRegistry', 'table')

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
            Created = {},
            InstanceCount = 0,
            _services = {},
            _sourceMaker = nil,
        }, Context)
    end
    function Context:getService(name)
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

            self._sourceMaker = (ok and type(maker) == 'function') and maker or false

            if not self._sourceMaker then
                self.Diagnostics:log('SourceMaker unavailable: ' .. tostring(maker))
            end
        end

        return self._sourceMaker or nil
    end
    function Context:track(instance)
        table.insert(self.Created, instance)
    end

    return Context
end
defs['Core/Document'] = function(script, require)
    local XMLDocument = require(script.Parent.Parent.XML.Document)
    local Node = require(script.Parent.Parent.XML.Node)
    local BinaryDocument = require(script.Parent.Parent.Binary.Document)
    local ChunkReader = require(script.Parent.Parent.Binary.ChunkReader)
    local Limits = require(script.Parent.Parent.Utilities.Limits)
    local Document = {}

    function Document.detect(data)
        if type(data) ~= 'string' then
            return nil
        end
        if ChunkReader.hasMagic(data) then
            return 'binary'
        end

        return 'xml'
    end
    function Document.read(data, options)
        options = options or {}

        local format = options.Format or Document.detect(data)

        if format == 'xml' then
            local model, err = XMLDocument.read(data)

            if not model then
                return nil, err, 'Document'
            end

            return model, nil, nil
        elseif format == 'binary' then
            if type(data) ~= 'string' then
                return nil, 'input must be a string containing RBXM binary data, got ' .. type(data), 'InvalidInput'
            end

            return BinaryDocument.read(data, options.Limits or Limits.resolve(nil), options.BinaryRegistry)
        end

        return nil, 
[[input must be a string containing RBXMX XML or RBXM binary data, got ]] .. type(data), 'InvalidInput'
    end
    function Document.walk(items, visit)
        local stackItems, stackDepths = {}, {}
        local top = 0

        for i = #items, 1, -1 do
            top = top + 1
            stackItems[top], stackDepths[top] = items[i], 1
        end

        while top > 0 do
            local item, depth = stackItems[top], stackDepths[top]

            stackItems[top], stackDepths[top] = nil, nil
            top = top - 1

            visit(item, depth)

            local children = item.Children

            for i = #children, 1, -1 do
                top = top + 1
                stackItems[top], stackDepths[top] = children[i], depth + 1
            end
        end
    end
    function Document.findProperty(item, name)
        for _, record in ipairs(item.Properties)do
            if record.Name == name then
                return record
            end
        end

        return nil
    end

    local function describeProperty(record)
        local out = {
            Name = record.Name,
            Type = record.Type,
        }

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

        for _, record in ipairs(item.Properties)do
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
        local stack = {
            {root, described},
        }

        while#stack > 0 do
            local top = table.remove(stack)
            local item, out = top[1], top[2]

            for _, child in ipairs(item.Children)do
                local childOut = describeItem(child)

                table.insert(out.Children, childOut)
                table.insert(stack, {child, childOut})
            end
        end

        return described
    end

    return Document
end
defs['Core/InstanceFactory'] = function(script, require)
    local PropertyParser = require(script.Parent.Parent.Serialization.PropertyParser)
    local EnumParser = require(script.Parent.Parent.Serialization.EnumParser)
    local ContentParser = require(script.Parent.Parent.Serialization.ContentParser)
    local TypeRegistry = require(script.Parent.Parent.Properties.TypeRegistry)
    local InstanceFactory = {}
    local SCRIPT_CLASSES = {
        Script = true,
        LocalScript = true,
        ModuleScript = true,
    }

    local function findProperty(item, name)
        for _, record in ipairs(item.Properties)do
            if record.Name == name then
                return record
            end
        end

        return nil
    end
    local function readProperty(ctx, item, name, info)
        local record = findProperty(item, name)

        if not record then
            return nil
        end

        local scoped = table.clone(info)

        scoped.Property = name
        scoped.Type = record.Type

        return PropertyParser.decode(ctx.Registry, ctx, record, scoped)
    end
    local function createPlain(ctx, className, info)
        local ok, result = pcall(Instance.new, className)

        if ok then
            return result
        end

        ctx.Diagnostics:increment('ClassesSubstituted')
        ctx.Diagnostics:warn(info, 'ClassSubstituted', (
[[cannot create class '%s' (unsupported, deprecated or removed): %s. Substituting a Folder so children and references still resolve]]):format(className, tostring(result)))

        local folder = Instance.new('Folder')

        folder.Name = className

        return folder
    end
    local function createScript(ctx, item, className, info)
        local diagnostics = ctx.Diagnostics
        local consumed = {}
        local source = nil
        local status, value = readProperty(ctx, item, 'Source', info)

        if status == PropertyParser.Status.Ok and type(value) == 'string' then
            source = value
            consumed.Source = true
        elseif status == nil then
            diagnostics:warn(info, 'MissingSource', 'script has no Source property; creating it empty')
        elseif status == PropertyParser.Status.Unsupported then
            diagnostics:unsupported(table.clone(info), value)
        else
            diagnostics:increment('PropertiesFailed')
            diagnostics:fail(table.clone(info), 'InvalidValue', 'Source is malformed: ' .. tostring(value))

            consumed.Source = true
        end

        local runContext = nil

        if className == 'Script' then
            local rcStatus, rcValue = readProperty(ctx, item, 'RunContext', info)

            if rcStatus == PropertyParser.Status.Ok and TypeRegistry.markerOf(rcValue) == 'Deferred' then
                local itemValue, err = EnumParser.fromEnum(Enum.RunContext, rcValue.Number)

                if itemValue then
                    if itemValue ~= Enum.RunContext.Legacy then
                        runContext = itemValue
                    end

                    consumed.RunContext = true
                else
                    diagnostics:increment('PropertiesFailed')
                    diagnostics:fail(table.clone(info), 'InvalidValue', 'RunContext: ' .. tostring(err))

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
                    diagnostics:increment('PropertiesAssigned')
                else
                    diagnostics:increment('PropertiesFailed')
                    diagnostics:fail(table.clone(info), 'AssignmentFailed', 'could not set RunContext: ' .. tostring(err))
                end
            end

            return bare, consumed
        end

        local instance = nil
        local builder = ctx.Options.ScriptBuilder
        local spec = {
            source = source,
            type = className,
            runcontext = runContext,
        }

        if builder then
            local ok, result = pcall(builder, spec)

            if ok and typeof(result) == 'Instance' then
                instance = result
            else
                diagnostics:fail(table.clone(info), 'ScriptBuilder', 'custom ScriptBuilder failed: ' .. tostring(result))
            end
        else
            local maker = ctx:getSourceMaker()

            if maker then
                local ok, result = pcall(maker, spec)

                if ok and typeof(result) == 'Instance' then
                    instance = result
                else
                    diagnostics:warn(info, 'SourceMaker', 'SourceMaker failed, trying direct Source assignment: ' .. tostring(result))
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
                diagnostics:increment('PropertiesFailed')
                diagnostics:fail(table.clone(info), 'ScriptSource', 
[[could not set script Source (no SourceMaker available and direct assignment failed): ]] .. tostring(err))
            end
        end

        diagnostics:increment('PropertiesAssigned')

        return instance, consumed
    end
    local function readFidelity(ctx, item, name, enumType, info)
        local status, value = readProperty(ctx, item, name, info)

        if status == PropertyParser.Status.Ok and TypeRegistry.markerOf(value) == 'Deferred' then
            local enumItem, err = EnumParser.fromEnum(enumType, value.Number)

            if enumItem then
                return enumItem
            end

            ctx.Diagnostics:fail(table.clone(info), 'InvalidValue', name .. ': ' .. tostring(err))
        end

        return nil
    end
    local function meshUri(ctx, item, info)
        for _, name in ipairs({
            'MeshContent',
            'MeshId',
        })do
            local status, value = readProperty(ctx, item, name, info)

            if status == PropertyParser.Status.Ok then
                local descriptor = nil

                if TypeRegistry.markerOf(value) == 'Content' then
                    descriptor = value.Descriptor
                elseif type(value) == 'string' then
                    descriptor = {
                        Kind = 'Uri',
                        Uri = value,
                    }
                end
                if descriptor and descriptor.Kind == 'Uri' and descriptor.Uri ~= '' and descriptor.Uri ~= 'null' then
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
            diagnostics:warn(info, 'MissingMesh', 
[[MeshPart has no valid MeshId/MeshContent; creating an empty MeshPart]])

            return Instance.new('MeshPart'), {}
        end

        local collision = readFidelity(ctx, item, 'CollisionFidelity', Enum.CollisionFidelity, info) or Enum.CollisionFidelity.Default
        local render = readFidelity(ctx, item, 'RenderFidelity', Enum.RenderFidelity, info) or Enum.RenderFidelity.Automatic
        local insertService = ctx:getService('InsertService')
        local lastError = 'InsertService is unavailable'

        if insertService then
            local attempts = {}
            local content = ContentParser.toContent(descriptor)

            if content ~= nil then
                table.insert(attempts, content)
            end

            table.insert(attempts, descriptor.Uri)

            for _, meshId in ipairs(attempts)do
                local ok, result = pcall(function()
                    return insertService:CreateMeshPartAsync(meshId, collision, render)
                end)

                if ok and result then
                    return result, {
                        MeshId = true,
                        MeshContent = true,
                        CollisionFidelity = true,
                        RenderFidelity = true,
                    }
                end

                lastError = tostring(result)
            end
        end

        diagnostics:fail(table.clone(info), 'MeshCreation', (
[[CreateMeshPartAsync failed for '%s': %s. Created an empty MeshPart instead]]):format(descriptor.Uri, lastError))

        return Instance.new('MeshPart'), {}
    end

    function InstanceFactory.create(ctx, item)
        local className = item.Class
        local referent = item.Referent
        local info = {
            Class = className,
            Referent = referent,
        }
        local instance, consumed
        local created = true

        if className == nil or className == '' then
            ctx.Diagnostics:fail(info, 'MalformedItem', 'item has no class name; substituting a Folder')

            instance, consumed = Instance.new('Folder'), {}
        elseif SCRIPT_CLASSES[className] then
            instance, consumed = createScript(ctx, item, className, info)
        elseif className == 'Terrain' then
            local workspaceService = ctx:getService('Workspace')
            local terrain = workspaceService and workspaceService:FindFirstChildOfClass('Terrain')

            if terrain then
                instance, consumed, created = terrain, {}, false
            else
                ctx.Diagnostics:warn(info, 'MissingTerrain', 
[[no Terrain instance available in Workspace; substituting a Folder]])

                instance, consumed = Instance.new('Folder'), {}
                instance.Name = 'Terrain'
            end
        elseif className == 'MeshPart' then
            instance, consumed = createMeshPart(ctx, item, info)
        else
            instance, consumed = createPlain(ctx, className, info), {}
        end
        if created then
            ctx:track(instance)
            ctx.Diagnostics:increment('InstancesCreated')
        end

        ctx.Diagnostics:log('created ' .. tostring(className) .. ' (referent ' .. tostring(referent) .. ')')

        return instance, consumed
    end

    return InstanceFactory
end
defs['Core/Loader'] = function(script, require)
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
    local function nameOf(item)
        for _, record in ipairs(item.Properties)do
            if record.Name == 'Name' then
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

        local info = {
            Class = item.Class,
            Referent = item.Referent,
            Instance = nameOf(item),
        }

        for _, record in ipairs(item.Properties)do
            PropertyAssigner.assign(ctx, instance, record, info, consumed)
        end

        item.Properties = nil

        return instance
    end
    local function buildTree(ctx, rootItem)
        local rootInstance = constructItem(ctx, rootItem)
        local stack = {
            {
                Item = rootItem,
                Instance = rootInstance,
                Next = 1,
            },
        }

        while#stack > 0 do
            local frame = stack[#stack]
            local childItem = frame.Item.Children[frame.Next]

            if childItem ~= nil then
                frame.Next = frame.Next + 1

                table.insert(stack, {
                    Item = childItem,
                    Instance = constructItem(ctx, childItem),
                    Next = 1,
                })
            else
                table.remove(stack)

                ctx.InstanceCount = ctx.InstanceCount + 1

                maybeYield(ctx)

                local parentFrame = stack[#stack]

                if parentFrame then
                    local ok, err = pcall(function()
                        frame.Instance.Parent = parentFrame.Instance
                    end)

                    if not ok then
                        ctx.Diagnostics:increment('PropertiesFailed')
                        ctx.Diagnostics:fail({
                            Class = frame.Item.Class,
                            Referent = frame.Item.Referent,
                            Property = 'Parent',
                        }, 'ParentAssignment', 'could not parent to ' .. tostring(parentFrame.Item.Class) .. ': ' .. tostring(err))
                    end
                end
            end
        end

        return rootInstance
    end
    local function recordDocumentIssues(ctx, model)
        for _, issue in ipairs(model.Issues)do
            local category = issue.Category or 'Document'

            if issue.Severity == 'Error' then
                ctx.Diagnostics:fail(nil, category, issue.Message)
            else
                ctx.Diagnostics:warn(nil, category, issue.Message)
            end
        end
        for _, message in ipairs(model.SharedStrings.Errors)do
            ctx.Diagnostics:fail(nil, 'SharedStrings', message)
        end

        local loaded = 0

        for _ in pairs(model.SharedStrings.Values)do
            loaded = loaded + 1
        end

        ctx.Diagnostics:increment('SharedStringsLoaded', loaded)

        ctx.SharedStrings = model.SharedStrings.Values
    end
    local function readModel(data, ctx, format)
        return Document.read(data, {
            Format = format,
            Limits = ctx.Options.Limits,
            BinaryRegistry = ctx.Options.BinaryRegistry,
        })
    end

    function Loader.load(data, options, format)
        local ctx = Context.new(options)
        local model, err = readModel(data, ctx, format)

        if not model then
            error('[zLoader] ' .. tostring(err), 0)
        end

        local roots = {}
        local ok, failure = pcall(function()
            recordDocumentIssues(ctx, model)

            for _, item in ipairs(model.Items)do
                table.insert(roots, buildTree(ctx, item))
            end

            ctx.References:resolveAll()
        end)

        if not ok then
            for _, created in ipairs(ctx.Created)do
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
    function Loader.parse(data, options, format)
        local ctx = Context.new(options)
        local model, err = readModel(data, ctx, format)

        if not model then
            error('[zLoader] ' .. tostring(err), 0)
        end

        local items

        if model.Format == 'binary' then
            items = model.Items
        else
            items = {}

            for _, item in ipairs(model.Items)do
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
    function Loader.validate(data, options, format)
        local result = {
            Valid = true,
            Errors = {},
            Warnings = {},
            UnsupportedTypes = {},
        }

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
            addError(tostring(err), {Category = category})

            result.Valid = false

            return result
        end

        result.Format = model.Format

        for _, issue in ipairs(model.Issues)do
            if issue.Severity == 'Error' then
                addError(issue.Message, {
                    Category = issue.Category,
                })
            else
                table.insert(result.Warnings, {
                    Message = issue.Message,
                    Category = issue.Category,
                })
            end
        end
        for _, message in ipairs(model.SharedStrings.Errors)do
            addError(message)
        end

        ctx.SharedStrings = model.SharedStrings.Values

        local referents = {}
        local refs = {}
        local info = {}

        Document.walk(model.Items, function(item)
            local referent = item.Referent

            if referent then
                if referents[referent] then
                    table.insert(result.Warnings, {
                        Message = "duplicate referent '" .. referent .. "'",
                        Referent = referent,
                    })
                end

                referents[referent] = true
            end

            local class = item.Class

            info.Class, info.Referent, info.Property, info.Type = class, referent, nil, nil

            if class == nil or class == '' then
                addError('item has no class name' .. (item.Line and (' (line ' .. tostring(item.Line) .. ')') or ''), info)

                return
            end

            for _, record in ipairs(item.Properties)do
                local __DARKLUA_CONTINUE_73 = false

                repeat
                    info.Property, info.Type = record.Name, record.Type

                    if not info.Property then
                        addError('property has no name' .. (record.Line and (' (line ' .. tostring(record.Line) .. ')') or ''), info)

                        __DARKLUA_CONTINUE_73 = true

                        break
                    end
                    if PropertyMap.resolve(info.Property) == 'Skip' then
                        __DARKLUA_CONTINUE_73 = true

                        break
                    end

                    local status, value = PropertyParser.decode(ctx.Registry, ctx, record, info)

                    if status == PropertyParser.Status.Unsupported then
                        local entry = table.clone(info)

                        entry.Message = value

                        table.insert(result.UnsupportedTypes, entry)
                    elseif status == PropertyParser.Status.Invalid then
                        addError(value, info)
                    elseif status == PropertyParser.Status.Ok and type(value) == 'table' and rawget(value, '__zLoaderMarker') == 'Reference' then
                        table.insert(refs, {
                            Referent = value.Referent,
                            Info = table.clone(info),
                        })
                    end

                    __DARKLUA_CONTINUE_73 = true
                until true

                if not __DARKLUA_CONTINUE_73 then
                    break
                end
            end
        end)

        for _, ref in ipairs(refs)do
            if ref.Referent ~= 'null' and not referents[ref.Referent] then
                addError("reference to unknown referent '" .. ref.Referent .. "'", ref.Info)
            end
        end

        result.Valid = #result.Errors == 0 and not (ctx.Options.Strict and #result.UnsupportedTypes > 0)

        return result
    end

    return Loader
end
defs['Core/PropertyAssigner'] = function(script, require)
    local PropertyMap = require(script.Parent.Parent.Properties.PropertyMap)
    local PropertyParser = require(script.Parent.Parent.Serialization.PropertyParser)
    local ContentParser = require(script.Parent.Parent.Serialization.ContentParser)
    local EnumParser = require(script.Parent.Parent.Serialization.EnumParser)
    local PropertyAssigner = {}

    function PropertyAssigner.classify(message)
        local lower = string.lower(tostring(message))

        if string.find(lower, 'is not a valid member', 1, true) then
            return 'UnknownProperty'
        elseif string.find(lower, 'read only', 1, true) or string.find(lower, 'read-only', 1, true) or string.find(lower, 'lacking capability', 1, true) or string.find(lower, 'cannot be assigned', 1, true) or string.find(lower, 'cannot write', 1, true) then
            return 'ReadOnly'
        elseif string.find(lower, 'expected', 1, true) or string.find(lower, 'invalid argument', 1, true) or string.find(lower, 'out of range', 1, true) then
            return 'InvalidValue'
        end

        return 'AssignmentFailed'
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

                entry = {
                    Kind = kind,
                    EnumType = kind == 'EnumItem' and current.EnumType or nil,
                }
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
    local function adaptContent(instance, property, descriptor)
        local kind = liveType(instance, property)

        if kind == 'Content' then
            local content = ContentParser.toContent(descriptor)

            if content == nil then
                return nil, 'Content datatype is not available in this environment'
            end

            return content
        elseif kind == 'string' then
            return ContentParser.toString(descriptor)
        end
        if string.sub(property, -7) == 'Content' then
            local content = ContentParser.toContent(descriptor)

            if content ~= nil then
                return content
            end
        end

        return ContentParser.toString(descriptor)
    end
    local function adaptNumber(instance, property, value)
        local kind, current = liveType(instance, property)

        if kind == 'BrickColor' then
            local ok, color = pcall(BrickColor.new, value)

            if ok then
                return color
            end

            return nil, 'invalid BrickColor number ' .. tostring(value)
        elseif kind == 'EnumItem' then
            return EnumParser.fromEnum(current, value)
        end

        return value
    end
    local function applyTags(instance, packed)
        for tag in string.gmatch(packed, '[^%z]+')do
            instance:AddTag(tag)
        end
    end
    local function record(ctx, info, category, message)
        local diagnostics = ctx.Diagnostics

        diagnostics:increment('PropertiesFailed')

        if category == 'UnknownProperty' or category == 'ReadOnly' then
            if ctx.Options.Strict then
                diagnostics:fail(info, category, message)
            else
                diagnostics:warn(info, category, message)
            end
        else
            diagnostics:fail(info, category, message)
        end
    end
    local function isPackedTags(serializedName, ptype)
        return serializedName == 'Tags' and (ptype == 'BinaryString' or ptype == 'String')
    end

    function PropertyAssigner.assign(ctx, instance, prop, info, consumed)
        local diagnostics = ctx.Diagnostics
        local serializedName = prop.Name
        local ptype = prop.Type

        info.Property = serializedName
        info.Type = ptype

        if not serializedName then
            diagnostics:increment('PropertiesFailed')
            diagnostics:fail(info, 'MalformedProperty', '<' .. tostring(ptype) .. '> property has no name')

            return
        end
        if consumed and consumed[serializedName] then
            return
        end

        local action, target, unsupported = PropertyMap.resolve(serializedName)

        if action == 'Skip' then
            if unsupported and PropertyParser.isEmpty(prop) then
                return
            end

            diagnostics:skip(info, unsupported and 'UnsupportedFormat' or 'Skipped', target)

            return
        end

        local realName = target
        local status, value = PropertyParser.decode(ctx.Registry, ctx, prop, info)

        if status == PropertyParser.Status.Unsupported then
            diagnostics:unsupported(info, value)

            return
        elseif status == PropertyParser.Status.Invalid then
            record(ctx, info, 'InvalidValue', value)

            return
        elseif status == PropertyParser.Status.NoValue then
            if diagnostics.Debug then
                diagnostics:log('no value to assign for ' .. serializedName)
            end

            return
        end

        local marker = type(value) == 'table' and rawget(value, '__zLoaderMarker') or nil

        if marker == 'Reference' then
            ctx.References:defer(instance, realName, value.Referent, table.clone(info))

            return
        elseif marker == 'Deferred' then
            local resolved, err = value.Resolve(instance, realName)

            if resolved == nil then
                record(ctx, info, 'InvalidValue', err or 'could not resolve value')

                return
            end

            value = resolved
        elseif marker == 'Content' then
            local adapted, err = adaptContent(instance, realName, value.Descriptor)

            if adapted == nil then
                record(ctx, info, 'InvalidValue', err or 'could not convert content')

                return
            end

            value = adapted
        elseif type(value) == 'number' and (ptype == 'int' or ptype == 'int64' or ptype == 'float' or ptype == 'double') then
            local adapted, err = adaptNumber(instance, realName, value)

            if adapted == nil then
                record(ctx, info, 'InvalidValue', err or 'could not convert number')

                return
            end

            value = adapted
        end
        if isPackedTags(serializedName, ptype) and type(value) == 'string' then
            local ok, err = pcall(applyTags, instance, value)

            if ok then
                diagnostics:increment('PropertiesAssigned')
            else
                record(ctx, info, 'AssignmentFailed', tostring(err))
            end

            return
        end

        local ok, err = pcall(writeProperty, instance, realName, value)

        if ok then
            diagnostics:increment('PropertiesAssigned')
        else
            record(ctx, info, PropertyAssigner.classify(err), tostring(err))
        end
    end

    return PropertyAssigner
end
defs['Core/ReferenceResolver'] = function(script, require)
    local ReferenceResolver = {}

    ReferenceResolver.__index = ReferenceResolver

    local function assignReference(instance, property, target)
        instance[property] = target
    end

    function ReferenceResolver.new(diagnostics)
        return setmetatable({
            _diagnostics = diagnostics,
            _referents = {},
            _pending = {},
        }, ReferenceResolver)
    end
    function ReferenceResolver:register(referent, instance)
        if referent == nil then
            return
        end
        if self._referents[referent] ~= nil then
            self._diagnostics:warn({
                Referent = referent,
                Class = instance.ClassName,
            }, 'DuplicateReferent', "referent '" .. referent .. 
[[' is used by more than one Item; later references resolve to the last one]])
        end

        self._referents[referent] = instance
    end
    function ReferenceResolver:isRegistered(referent)
        return self._referents[referent] ~= nil
    end
    function ReferenceResolver:defer(instance, property, referent, info)
        table.insert(self._pending, {
            Instance = instance,
            Property = property,
            Referent = referent,
            Info = info,
        })
    end
    function ReferenceResolver:pendingCount()
        return #self._pending
    end
    function ReferenceResolver:resolveAll()
        local diagnostics = self._diagnostics

        for _, entry in ipairs(self._pending)do
            local info = entry.Info
            local target
            local ok = true

            if entry.Referent ~= 'null' then
                target = self._referents[entry.Referent]

                if target == nil then
                    ok = false

                    diagnostics:increment('ReferencesFailed')
                    diagnostics:fail(info, 'UnresolvedReference', "no Item with referent '" .. entry.Referent .. "' exists in this file")
                end
            end
            if ok then
                local success, err = pcall(assignReference, entry.Instance, entry.Property, target)

                if success then
                    diagnostics:increment('ReferencesResolved')
                else
                    diagnostics:increment('ReferencesFailed')
                    diagnostics:fail(info, 'ReferenceAssignment', "could not assign reference '" .. entry.Referent .. "': " .. tostring(err))
                end
            end
        end

        self._pending = {}
    end

    return ReferenceResolver
end
defs['Properties/PropertyMap'] = function(script, require)
    local PropertyMap = {}

    PropertyMap.Map = {
        ['size'] = 'Size',
        ['shape'] = 'Shape',
        ['formFactorRaw'] = 'FormFactor',
        ['Color3uint8'] = 'Color',
        ['MaterialVariantSerialized'] = 'MaterialVariant',
        ['Part0Internal'] = 'Part0',
        ['Part1Internal'] = 'Part1',
        ['AttributesSerialize'] = false,
        ['PhysicsData'] = false,
        ['MeshData'] = false,
        ['MeshData2'] = false,
        ['ChildData'] = false,
        ['ChildData2'] = false,
        ['Capabilities'] = false,
        ['DefinesCapabilities'] = false,
        ['SourceAssetId'] = false,
        ['UniqueId'] = false,
        ['ScriptGuid'] = false,
        ['LocalizationMatchIdentifier'] = false,
        ['LocalizationMatchedSourceText'] = false,
        ['TexturePack'] = false,
        ['TexturePackMetadata'] = false,
        ['Source'] = false,
        ['RunContext'] = false,
    }
    PropertyMap.SkipReasons = {
        AttributesSerialize = 'Attributes use an undocumented packed binary format',
        PhysicsData = 
[[CSG PhysicsData is an undocumented binary format; unions will look like their bounding box]],
        MeshData = 'CSG mesh data is an undocumented binary format',
        MeshData2 = 'CSG mesh data is an undocumented binary format',
        ChildData = 'CSG child data is an undocumented binary format',
        ChildData2 = 'CSG child data is an undocumented binary format',
        Capabilities = 
[[SecurityCapabilities cannot be written without Roblox security permission]],
        DefinesCapabilities = 
[[SecurityCapabilities cannot be written without Roblox security permission]],
        SourceAssetId = 'read-only; engine assigns it',
        UniqueId = 'read-only; engine assigns it',
        ScriptGuid = 'internal; not scriptable',
        LocalizationMatchIdentifier = 'internal localization bookkeeping; not scriptable',
        LocalizationMatchedSourceText = 'internal localization bookkeeping; not scriptable',
        TexturePack = 'legacy property; not settable',
        TexturePackMetadata = 'legacy property; not settable',
        Source = 
[[only valid on script classes, where InstanceFactory applies it]],
        RunContext = 'only valid on Script, where InstanceFactory applies it',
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

    function PropertyMap.resolve(serializedName)
        local hit = memo[serializedName]

        if hit then
            return hit[1], hit[2], hit[3]
        end

        local action, target, unsupported
        local mapped = PropertyMap.Map[serializedName]

        if mapped == false then
            action, target, unsupported = 'Skip', PropertyMap.SkipReasons[serializedName] or 'explicitly skipped', PropertyMap.Unsupported[serializedName] == true
        elseif type(mapped) == 'string' then
            action, target = 'Rename', mapped
        else
            action, target = 'Default', (string.gsub(serializedName, '^%l', string.upper))
        end
        if memoSize < MEMO_LIMIT then
            memoSize = memoSize + 1
            memo[serializedName] = {action, target, unsupported}
        end

        return action, target, unsupported
    end
    function PropertyMap.register(serializedName, target, reason, unsupported)
        table.clear(memo)

        memoSize = 0
        PropertyMap.Map[serializedName] = target

        if target == false then
            PropertyMap.SkipReasons[serializedName] = reason or 'explicitly skipped'
            PropertyMap.Unsupported[serializedName] = unsupported or nil
        end
    end

    return PropertyMap
end
defs['Properties/TypeHandlers/CFrame'] = function(script, require)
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
        registry:register('CoordinateFrame', parseCFrame)
        registry:register('CFrame', parseCFrame)
        registry:register('OptionalCoordinateFrame', function(node)
            local inner = Node.firstChild(node, 'CFrame') or Node.firstChild(node, 'CoordinateFrame')

            if not inner then
                return TypeRegistry.NoValue
            end

            return parseCFrame(inner)
        end)
    end

    return CFrameHandlers
end
defs['Properties/TypeHandlers/Color'] = function(script, require)
    local Node = require(script.Parent.Parent.Parent.XML.Node)
    local Fields = require(script.Parent.Parent.Parent.Utilities.Fields)
    local Values = require(script.Parent.Parent.Parent.Serialization.Values)
    local Color = {}

    local function hasElementChildren(node)
        for _, child in ipairs(node.children)do
            if child.tag ~= nil then
                return true
            end
        end

        return false
    end

    function Color.register(registry)
        registry:register('Color3', function(node)
            if Node.firstChild(node, 'R') then
                local v, err = Fields.numbers(node, {
                    'R',
                    'G',
                    'B',
                })

                if not v then
                    return nil, err
                end

                return Color3.new(v[1], v[2], v[3])
            end

            local uintNode = Node.firstChild(node, 'uint')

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

            return nil, 'expected <R>/<G>/<B>, <uint> or a packed integer'
        end)
        registry:register('Color3uint8', function(node)
            if Node.firstChild(node, 'R') then
                local v, err = Fields.numbers(node, {
                    'R',
                    'G',
                    'B',
                })

                if not v then
                    return nil, err
                end

                for i, n in ipairs(v)do
                    if n ~= math.floor(n) or n < 0 or n > 255 then
                        return nil, 'color byte out of range 0-255: ' .. tostring(n)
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
defs['Properties/TypeHandlers/Geometry'] = function(script, require)
    local Node = require(script.Parent.Parent.Parent.XML.Node)
    local Fields = require(script.Parent.Parent.Parent.Utilities.Fields)
    local TypeRegistry = require(script.Parent.Parent.TypeRegistry)
    local Values = require(script.Parent.Parent.Parent.Serialization.Values)
    local Geometry = {}

    function Geometry.register(registry)
        registry:register('PhysicalProperties', function(node)
            local custom = Node.childText(node, 'CustomPhysics')

            if custom == 'false' then
                return TypeRegistry.NoValue
            elseif custom ~= nil and custom ~= 'true' then
                return nil, "<CustomPhysics> must be 'true' or 'false', got '" .. custom .. "'"
            end

            local v, err = Fields.numbers(node, {
                'Density',
                'Friction',
                'Elasticity',
                'FrictionWeight',
                'ElasticityWeight',
            })

            if not v then
                return nil, err
            end

            local acoustic = nil

            if Node.firstChild(node, 'AcousticAbsorption') then
                local a, aerr = Fields.number(node, 'AcousticAbsorption')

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
defs['Properties/TypeHandlers/Miscellaneous'] = function(script, require)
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
        registry:register('Font', function(node)
            local family = nil
            local familyNode = Node.firstChild(node, 'Family')

            if familyNode then
                local url = Node.firstChild(familyNode, 'url') or Node.firstChild(familyNode, 'uri')
                local text = url and Node.trimmedText(url) or Node.trimmedText(familyNode)

                if text ~= '' then
                    family = text
                end
            end

            local weight = nil
            local weightText = Node.childText(node, 'Weight')

            if weightText then
                local item, err = enumFromText(Enum.FontWeight, weightText)

                if not item then
                    return nil, 'Weight: ' .. err
                end

                weight = item
            end

            local style = nil
            local styleText = Node.childText(node, 'Style')

            if styleText then
                local item, err = enumFromText(Enum.FontStyle, styleText)

                if not item then
                    return nil, 'Style: ' .. err
                end

                style = item
            end

            return Values.font(family, weight, style)
        end)
    end

    return Miscellaneous
end
defs['Properties/TypeHandlers/Primitive'] = function(script, require)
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

        registry:register('string', exactText)
        registry:register('ProtectedString', exactText)
        registry:register('BinaryString', function(node)
            return BinaryString.decode(node)
        end)
        registry:register('SharedString', function(node, ctx)
            local key = Node.trimmedText(node)

            if key == '' then
                return nil, 'SharedString has no identifier'
            end

            return SharedStrings.resolve(ctx, key)
        end)
        registry:register('bool', function(node)
            local text = Node.trimmedText(node)

            if text == 'true' then
                return true
            elseif text == 'false' then
                return false
            end

            return nil, "expected 'true' or 'false', got '" .. text .. "'"
        end)

        for _, name in ipairs({
            'float',
            'double',
            'int',
            'int64',
        })do
            registry:register(name, integerNode)
        end

        registry:register('token', function(node)
            local number = Fields.parseNumber(Node.rawText(node))

            if number == nil or number ~= math.floor(number) then
                return nil, "token must be an integer, got '" .. Node.trimmedText(node) .. "'"
            end

            return Values.token(number)
        end)
        registry:register('BrickColor', function(node)
            local number = Fields.parseNumber(Node.rawText(node))

            if number == nil or number ~= math.floor(number) then
                return nil, "BrickColor must be an integer palette number, got '" .. Node.trimmedText(node) .. "'"
            end

            return Values.brickColor(number)
        end)
        registry:register('Ref', function(node)
            local text = Node.trimmedText(node)

            if text == '' then
                text = 'null'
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

        registry:register('Content', content)
        registry:register('ContentId', content)
        registry:register('SecurityCapabilities', function(node)
            return Fields.packedInteger(node)
        end)
    end

    return Primitive
end
defs['Properties/TypeHandlers/Sequence'] = function(script, require)
    local Node = require(script.Parent.Parent.Parent.XML.Node)
    local Fields = require(script.Parent.Parent.Parent.Utilities.Fields)
    local Values = require(script.Parent.Parent.Parent.Serialization.Values)
    local Sequence = {}

    local function hasKeypointChildren(node)
        return Node.firstChild(node, 'Keypoint') ~= nil
    end

    function Sequence.register(registry)
        registry:register('NumberSequence', function(node)
            local rows = {}

            if hasKeypointChildren(node) then
                for _, kp in ipairs(Node.childrenWithTag(node, 'Keypoint'))do
                    local v, err = Fields.numbers(kp, {
                        'Time',
                        'Value',
                    })

                    if not v then
                        return nil, 'keypoint: ' .. err
                    end

                    local envelope = 0

                    if Node.firstChild(kp, 'Envelope') then
                        local e, eerr = Fields.number(kp, 'Envelope')

                        if not e then
                            return nil, 'keypoint: ' .. eerr
                        end

                        envelope = e
                    end

                    table.insert(rows, {
                        v[1],
                        v[2],
                        envelope,
                    })
                end
            else
                local nums, err = Fields.numberList(node)

                if not nums then
                    return nil, err
                end
                if #nums % 3 ~= 0 then
                    return nil, 
[[NumberSequence data must be groups of 3 numbers (time value envelope), got ]] .. #nums
                end

                for i = 1, #nums, 3 do
                    table.insert(rows, {
                        nums[i],
                        nums[i + 1],
                        nums[i + 2],
                    })
                end
            end

            return Values.numberSequence(rows)
        end)
        registry:register('ColorSequence', function(node)
            local rows = {}

            if hasKeypointChildren(node) then
                for _, kp in ipairs(Node.childrenWithTag(node, 'Keypoint'))do
                    local v, err = Fields.numbers(kp, {
                        'Time',
                        'R',
                        'G',
                        'B',
                    })

                    if not v then
                        return nil, 'keypoint: ' .. err
                    end

                    table.insert(rows, v)
                end
            else
                local nums, err = Fields.numberList(node)

                if not nums then
                    return nil, err
                end
                if #nums % 5 ~= 0 then
                    return nil, 
[[ColorSequence data must be groups of 5 numbers (time r g b a), got ]] .. #nums
                end

                for i = 1, #nums, 5 do
                    table.insert(rows, {
                        nums[i],
                        nums[i + 1],
                        nums[i + 2],
                        nums[i + 3],
                    })
                end
            end

            return Values.colorSequence(rows)
        end)
        registry:register('NumberRange', function(node)
            local minNode, maxNode = Node.firstChild(node, 'min'), Node.firstChild(node, 'max')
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
                    return nil, 'NumberRange needs a minimum and a maximum'
                end

                minv, maxv = nums[1], nums[2]
            end
            if minv == nil or maxv == nil then
                return nil, 'NumberRange bounds must be numbers'
            end

            return Values.numberRange(minv, maxv)
        end)
    end

    return Sequence
end
defs['Properties/TypeHandlers/Vector'] = function(script, require)
    local Node = require(script.Parent.Parent.Parent.XML.Node)
    local Fields = require(script.Parent.Parent.Parent.Utilities.Fields)
    local Values = require(script.Parent.Parent.Parent.Serialization.Values)
    local Vector = {}

    function Vector.register(registry)
        registry:register('Vector3', function(node)
            local v, err = Fields.numbers(node, {
                'X',
                'Y',
                'Z',
            })

            if not v then
                return nil, err
            end

            return Vector3.new(v[1], v[2], v[3])
        end)
        registry:register('Vector2', function(node)
            local v, err = Fields.numbers(node, {
                'X',
                'Y',
            })

            if not v then
                return nil, err
            end

            return Vector2.new(v[1], v[2])
        end)
        registry:register('Vector3int16', function(node)
            local v, err = Fields.numbers(node, {
                'X',
                'Y',
                'Z',
            })

            if not v then
                return nil, err
            end

            return Values.vector3int16(v[1], v[2], v[3])
        end)
        registry:register('Vector2int16', function(node)
            local v, err = Fields.numbers(node, {
                'X',
                'Y',
            })

            if not v then
                return nil, err
            end

            return Values.vector2int16(v[1], v[2])
        end)
        registry:register('UDim', function(node)
            local v, err = Fields.numbers(node, {
                'S',
                'O',
            })

            if not v then
                return nil, err
            end

            return UDim.new(v[1], v[2])
        end)
        registry:register('UDim2', function(node)
            local v, err = Fields.numbers(node, {
                'XS',
                'XO',
                'YS',
                'YO',
            })

            if not v then
                return nil, err
            end

            return UDim2.new(v[1], v[2], v[3], v[4])
        end)

        local function corner(parent, tag)
            local child = Node.firstChild(parent, tag)

            if not child then
                return nil, 'missing <' .. tag .. '> element'
            end

            return Fields.numbers(child, {
                'X',
                'Y',
            })
        end
        local function rect(node)
            local min, err = corner(node, 'min')

            if not min then
                return nil, err
            end

            local max, err2 = corner(node, 'max')

            if not max then
                return nil, err2
            end

            return Rect.new(min[1], min[2], max[1], max[2])
        end

        registry:register('Rect2D', rect)
        registry:register('Rect', rect)
        registry:register('Ray', function(node)
            local function vec(tag)
                local child = Node.firstChild(node, tag)

                if not child then
                    return nil, 'missing <' .. tag .. '> element'
                end

                local v, err = Fields.numbers(child, {
                    'X',
                    'Y',
                    'Z',
                })

                if not v then
                    return nil, '<' .. tag .. '>: ' .. err
                end

                return Vector3.new(v[1], v[2], v[3])
            end

            local origin, err = vec('origin')

            if not origin then
                return nil, err
            end

            local direction, err2 = vec('direction')

            if not direction then
                return nil, err2
            end

            return Ray.new(origin, direction)
        end)

        local function mask(node, tag, bits)
            local child = Node.firstChild(node, tag)

            if not child then
                return nil, 'missing <' .. tag .. '> element'
            end

            local value = Fields.parseNumber(Node.rawText(child))

            if value == nil or value ~= math.floor(value) or value < 0 or value >= 2 ^ bits then
                return nil, '<' .. tag .. '> must be an integer between 0 and ' .. (2 ^ bits - 1)
            end

            return value
        end

        registry:register('Faces', function(node)
            local m, err = mask(node, 'faces', 6)

            if not m then
                return nil, err
            end

            return Values.faces(m)
        end)
        registry:register('Axes', function(node)
            local m, err = mask(node, 'axes', 3)

            if not m then
                return nil, err
            end

            return Values.axes(m)
        end)
    end

    return Vector
end
defs['Properties/TypeRegistry'] = function(script, require)
    local TypeRegistry = {}

    TypeRegistry.__index = TypeRegistry
    TypeRegistry.NoValue = table.freeze({
        __zLoaderMarker = 'NoValue',
    })

    function TypeRegistry.deferred(resolve)
        return {
            __zLoaderMarker = 'Deferred',
            Resolve = resolve,
        }
    end
    function TypeRegistry.reference(referent)
        return {
            __zLoaderMarker = 'Reference',
            Referent = referent,
        }
    end
    function TypeRegistry.markerOf(value)
        if type(value) == 'table' then
            return rawget(value, '__zLoaderMarker')
        end

        return nil
    end
    function TypeRegistry.new()
        return setmetatable({_handlers = {}}, TypeRegistry)
    end
    function TypeRegistry:register(typeName, handler, overwrite)
        assert(type(typeName) == 'string' and typeName ~= '', 'type name must be a non-empty string')
        assert(type(handler) == 'function', 'handler must be a function')

        if self._handlers[typeName] and not overwrite then
            error((
[[a handler for '%s' is already registered (pass overwrite = true to replace it)]]):format(typeName), 2)
        end

        self._handlers[typeName] = handler
    end
    function TypeRegistry:unregister(typeName)
        self._handlers[typeName] = nil
    end
    function TypeRegistry:get(typeName)
        return self._handlers[typeName]
    end
    function TypeRegistry:has(typeName)
        return self._handlers[typeName] ~= nil
    end
    function TypeRegistry:list()
        local names = {}

        for name in pairs(self._handlers)do
            table.insert(names, name)
        end

        table.sort(names)

        return names
    end

    return TypeRegistry
end
defs['Serialization/Base64'] = function(script, require)
    local Base64 = {}
    local ALPHABET = 
[[ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/]]
    local LOOKUP = {}

    for i = 1, #ALPHABET do
        LOOKUP[string.byte(ALPHABET, i)] = i - 1
    end

    function Base64.decode(data)
        local out = {}
        local buffer, bits = 0, 0
        local padding = 0
        local count = 0

        for i = 1, #data do
            local __DARKLUA_CONTINUE_86 = false

            repeat
                local byte = string.byte(data, i)

                if byte == 32 or byte == 9 or byte == 10 or byte == 13 then
                    __DARKLUA_CONTINUE_86 = true

                    break
                end
                if byte == 61 then
                    padding = padding + 1
                    __DARKLUA_CONTINUE_86 = true

                    break
                end
                if padding > 0 then
                    return nil, 'data after Base64 padding'
                end

                local value = LOOKUP[byte]

                if value == nil then
                    return nil, string.format('invalid Base64 character %q at offset %d', string.char(byte), i)
                end

                count = count + 1
                buffer = bit32.bor(bit32.lshift(bit32.band(buffer, 0xffff), 6), value)
                bits = bits + 6

                if bits >= 8 then
                    bits = bits - 8

                    table.insert(out, string.char(bit32.band(bit32.rshift(buffer, bits), 0xff)))
                end

                __DARKLUA_CONTINUE_86 = true
            until true

            if not __DARKLUA_CONTINUE_86 then
                break
            end
        end

        if padding > 2 or count % 4 == 1 then
            return nil, 'truncated Base64 data'
        end

        return table.concat(out), nil
    end
    function Base64.encode(data)
        local out = {}

        for i = 1, #data, 3 do
            local a, b, c = string.byte(data, i, i + 2)
            local n = bit32.lshift(a, 16) + bit32.lshift(b or 0, 8) + (c or 0)
            local c1 = bit32.band(bit32.rshift(n, 18), 63)
            local c2 = bit32.band(bit32.rshift(n, 12), 63)
            local c3 = bit32.band(bit32.rshift(n, 6), 63)
            local c4 = bit32.band(n, 63)

            table.insert(out, string.sub(ALPHABET, c1 + 1, c1 + 1))
            table.insert(out, string.sub(ALPHABET, c2 + 1, c2 + 1))
            table.insert(out, b and string.sub(ALPHABET, c3 + 1, c3 + 1) or '=')
            table.insert(out, c and string.sub(ALPHABET, c4 + 1, c4 + 1) or '=')
        end

        return table.concat(out)
    end

    return Base64
end
defs['Serialization/BinaryString'] = function(script, require)
    local Base64 = require(script.Parent.Base64)
    local Node = require(script.Parent.Parent.XML.Node)
    local BinaryString = {}

    function BinaryString.decode(node)
        local decoded, err = Base64.decode(Node.rawText(node))

        if decoded == nil then
            return nil, 'invalid Base64 payload: ' .. (err or 'unknown error')
        end

        return decoded, nil
    end

    return BinaryString
end
defs['Serialization/ContentParser'] = function(script, require)
    local Node = require(script.Parent.Parent.XML.Node)
    local ContentParser = {}

    function ContentParser.parse(node)
        local element = nil

        for _, child in ipairs(node.children)do
            if child.tag ~= nil then
                element = child

                break
            end
        end

        if not element then
            local text = Node.trimmedText(node)

            if text == '' then
                return {
                    Kind = 'None',
                }, nil
            end

            return {
                Kind = 'Uri',
                Uri = text,
            }, nil
        end

        local tag = element.tag

        if tag == 'null' then
            return {
                Kind = 'None',
            }, nil
        elseif tag == 'url' or tag == 'uri' then
            local uri = Node.trimmedText(element)

            if uri == '' then
                return {
                    Kind = 'None',
                }, nil
            end

            return {
                Kind = 'Uri',
                Uri = uri,
            }, nil
        elseif tag == 'Ref' or tag == 'Object' then
            return nil, 
[[Content.fromObject references are not supported (object-backed content cannot be reconstructed from XML)]]
        end

        return nil, 'unrecognised Content child element <' .. tostring(tag) .. '>'
    end
    function ContentParser.toString(descriptor)
        return descriptor.Uri or ''
    end
    function ContentParser.toContent(descriptor)
        if Content == nil then
            return nil
        end
        if descriptor.Kind == 'None' then
            return Content.none
        end

        return Content.fromUri(descriptor.Uri)
    end

    return ContentParser
end
defs['Serialization/EnumParser'] = function(script, require)
    local EnumParser = {}
    local itemsByValue = setmetatable({}, {
        __mode = 'k',
    })

    local function indexOf(enumType)
        local index = itemsByValue[enumType]

        if index == nil then
            index = {}

            for _, item in ipairs(enumType:GetEnumItems())do
                if index[item.Value] == nil then
                    index[item.Value] = item
                end
            end

            itemsByValue[enumType] = index
        end

        return index
    end

    function EnumParser.fromEnum(enumType, value)
        local item = indexOf(enumType)[value]

        if item ~= nil then
            return item, nil
        end

        return nil, string.format('%d is not a valid value of Enum.%s', value, tostring(enumType))
    end
    function EnumParser.fromName(enumType, name)
        for _, item in ipairs(enumType:GetEnumItems())do
            if item.Name == name then
                return item, nil
            end
        end

        return nil, string.format("'%s' is not a member of Enum.%s", name, tostring(enumType))
    end

    local function readProperty(instance, propertyName)
        return instance[propertyName]
    end

    local enumTypes = {}

    function EnumParser.fromInstanceProperty(instance, propertyName, value)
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
                return nil, 'cannot determine enum type: ' .. tostring(current)
            end
            if typeof(current) ~= 'EnumItem' then
                return nil, string.format('property is %s, not an enum', typeof(current))
            end

            enumType = current.EnumType
            byProperty[propertyName] = enumType
        end

        return EnumParser.fromEnum(enumType, value)
    end

    return EnumParser
end
defs['Serialization/PropertyParser'] = function(script, require)
    local TypeRegistry = require(script.Parent.Parent.Properties.TypeRegistry)
    local Node = require(script.Parent.Parent.XML.Node)
    local SharedStrings = require(script.Parent.SharedStrings)
    local Handlers = script.Parent.Parent.Properties.TypeHandlers
    local PropertyParser = {}

    PropertyParser.Status = {
        Ok = 'Ok',
        NoValue = 'NoValue',
        Invalid = 'Invalid',
        Unsupported = 'Unsupported',
    }

    function PropertyParser.createRegistry()
        local registry = TypeRegistry.new()

        for _, name in ipairs({
            'Primitive',
            'Vector',
            'CFrame',
            'Color',
            'Sequence',
            'Geometry',
            'Miscellaneous',
        })do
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
            return PropertyParser.Status.Invalid, err or 'malformed value'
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
            return PropertyParser.Status.Invalid, 'property has no value'
        end
        if value == TypeRegistry.NoValue then
            return PropertyParser.Status.NoValue, nil
        end
        if type(value) == 'table' and rawget(value, '__zLoaderMarker') == 'SharedString' then
            local resolved, err = SharedStrings.resolve(ctx, value.Key)

            if resolved == nil then
                return PropertyParser.Status.Invalid, err
            end

            return PropertyParser.Status.Ok, resolved
        end

        return PropertyParser.Status.Ok, value
    end
    function PropertyParser.isEmpty(record)
        if record.Node ~= nil then
            return Node.trimmedText(record.Node) == '' and #record.Node.children == 0
        end

        return record.Empty == true
    end
    function PropertyParser.stringValue(record)
        if record.Node ~= nil then
            if record.Type == 'string' then
                return Node.rawText(record.Node)
            end

            return nil
        end
        if type(record.Value) == 'string' then
            return record.Value
        end

        return nil
    end

    return PropertyParser
end
defs['Serialization/SharedStrings'] = function(script, require)
    local Base64 = require(script.Parent.Base64)
    local Node = require(script.Parent.Parent.XML.Node)
    local SharedStrings = {}
    local KEY_ATTRIBUTES = {
        'md5',
        'hash',
        'key',
        'id',
    }

    function SharedStrings.parse(root)
        local result = {
            Values = {},
            Errors = {},
        }
        local section = Node.firstChild(root, 'SharedStrings')

        if not section then
            return result
        end

        for _, entry in ipairs(Node.childrenWithTag(section, 'SharedString'))do
            local __DARKLUA_CONTINUE_92 = false

            repeat
                local key = nil

                for _, attribute in ipairs(KEY_ATTRIBUTES)do
                    if entry.attrs[attribute] then
                        key = entry.attrs[attribute]

                        break
                    end
                end

                if not key then
                    table.insert(result.Errors, string.format('line %d: <SharedString> has no identifier attribute', entry.line or 0))

                    __DARKLUA_CONTINUE_92 = true

                    break
                end

                local decoded, err = Base64.decode(Node.rawText(entry))

                if decoded == nil then
                    table.insert(result.Errors, string.format("SharedString '%s': %s", key, err or 'invalid Base64'))

                    __DARKLUA_CONTINUE_92 = true

                    break
                end

                result.Values[key] = decoded
                __DARKLUA_CONTINUE_92 = true
            until true

            if not __DARKLUA_CONTINUE_92 then
                break
            end
        end

        return result
    end
    function SharedStrings.lookup(values, key)
        return values[(string.gsub(key, '^%s*(.-)%s*$', '%1'))]
    end
    function SharedStrings.resolve(ctx, key)
        local values = ctx and ctx.SharedStrings
        local value = nil

        if values then
            value = SharedStrings.lookup(values, key)
        end
        if value == nil then
            if ctx and ctx.Diagnostics then
                ctx.Diagnostics:increment('SharedStringsUnresolved')
            end

            return nil, "unresolved SharedString '" .. key .. "'"
        end

        return value, nil
    end

    return SharedStrings
end
defs['Serialization/Values'] = function(script, require)
    local TypeRegistry = require(script.Parent.Parent.Properties.TypeRegistry)
    local EnumParser = require(script.Parent.EnumParser)
    local Values = {}
    local tokenCache = {}
    local tokenCacheSize = 0
    local TOKEN_CACHE_LIMIT = 4096

    function Values.token(number)
        local cached = tokenCache[number]

        if cached then
            return cached
        end

        local deferred = TypeRegistry.deferred(function(instance, propertyName)
            return EnumParser.fromInstanceProperty(instance, propertyName, number)
        end)

        deferred.Number = number

        if tokenCacheSize < TOKEN_CACHE_LIMIT then
            tokenCacheSize = tokenCacheSize + 1
            tokenCache[number] = deferred
        end

        return deferred
    end
    function Values.reference(referent)
        return TypeRegistry.reference(referent)
    end
    function Values.content(descriptor)
        return {
            __zLoaderMarker = 'Content',
            Descriptor = descriptor,
        }
    end
    function Values.sharedString(key)
        return {
            __zLoaderMarker = 'SharedString',
            Key = key,
        }
    end
    function Values.brickColor(number)
        local ok, color = pcall(BrickColor.new, number)

        if not ok then
            return nil, 'invalid BrickColor number ' .. tostring(number)
        end

        return color
    end
    function Values.color3Packed(packed)
        return Color3.new(bit32.band(bit32.rshift(packed, 16), 255) / 255, bit32.band(bit32.rshift(packed, 8), 255) / 255, bit32.band(packed, 255) / 255)
    end
    function Values.color3Bytes(r, g, b)
        return Color3.new(r / 255, g / 255, b / 255)
    end

    local function int16Problem(values, names)
        for index, value in ipairs(values)do
            if value ~= math.floor(value) or value < -32768 or value > 32767 then
                return '<' .. names[index] .. '> must be an int16, got ' .. tostring(value)
            end
        end

        return nil
    end

    function Values.vector3int16(x, y, z)
        local problem = int16Problem({x, y, z}, {
            'X',
            'Y',
            'Z',
        })

        if problem then
            return nil, problem
        end

        return Vector3int16.new(x, y, z)
    end
    function Values.vector2int16(x, y)
        local problem = int16Problem({x, y}, {
            'X',
            'Y',
        })

        if problem then
            return nil, problem
        end

        return Vector2int16.new(x, y)
    end

    Values.FaceOrder = {
        'Right',
        'Top',
        'Back',
        'Left',
        'Bottom',
        'Front',
    }

    function Values.faces(mask)
        local args = {}

        for index, name in ipairs(Values.FaceOrder)do
            if bit32.band(mask, bit32.lshift(1, index - 1)) ~= 0 then
                table.insert(args, Enum.NormalId[name])
            end
        end

        return Faces.new(table.unpack(args))
    end

    local AXIS_ORDER = {
        'X',
        'Y',
        'Z',
    }

    function Values.axes(mask)
        local args = {}

        for index, name in ipairs(AXIS_ORDER)do
            if bit32.band(mask, bit32.lshift(1, index - 1)) ~= 0 then
                table.insert(args, Enum.Axis[name])
            end
        end

        return Axes.new(table.unpack(args))
    end

    Values.CFrameComponents = {
        'X',
        'Y',
        'Z',
        'R00',
        'R01',
        'R02',
        'R10',
        'R11',
        'R12',
        'R20',
        'R21',
        'R22',
    }

    function Values.cframe(v)
        for index, n in ipairs(v)do
            if n ~= n or n == math.huge or n == -math.huge then
                return nil, '<' .. Values.CFrameComponents[index] .. '> must be finite'
            end
        end

        return CFrame.new(table.unpack(v))
    end
    function Values.cframeFromNumbers(
        x,
        y,
        z,
        r00,
        r01,
        r02,
        r10,
        r11,
        r12,
        r20,
        r21,
        r22
    )
        if x - x == 0 and y - y == 0 and z - z == 0 and r00 - r00 == 0 and r01 - r01 == 0 and r02 - r02 == 0 and r10 - r10 == 0 and r11 - r11 == 0 and r12 - r12 == 0 and r20 - r20 == 0 and r21 - r21 == 0 and r22 - r22 == 0 then
            return CFrame.new(x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22)
        end

        return Values.cframe({
            x,
            y,
            z,
            r00,
            r01,
            r02,
            r10,
            r11,
            r12,
            r20,
            r21,
            r22,
        })
    end

    local function checkTimes(times)
        if #times < 2 then
            return 'a sequence needs at least 2 keypoints, found ' .. #times
        end
        if times[1] ~= 0 then
            return 'first keypoint time must be 0, got ' .. tostring(times[1])
        end
        if times[#times] ~= 1 then
            return 'last keypoint time must be 1, got ' .. tostring(times[#times])
        end

        for i = 2, #times do
            if times[i] < times[i - 1] then
                return 'keypoint times must be in ascending order'
            end
        end

        return nil
    end

    function Values.numberSequence(rows)
        local times = {}

        for i, row in ipairs(rows)do
            times[i] = row[1]
        end

        local problem = checkTimes(times)

        if problem then
            return nil, problem
        end

        local keypoints = {}

        for _, row in ipairs(rows)do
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

        for i, row in ipairs(rows)do
            times[i] = row[1]
        end

        local problem = checkTimes(times)

        if problem then
            return nil, problem
        end

        local keypoints = {}

        for _, row in ipairs(rows)do
            table.insert(keypoints, ColorSequenceKeypoint.new(row[1], Color3.new(row[2], row[3], row[4])))
        end

        local ok, result = pcall(ColorSequence.new, keypoints)

        if not ok then
            return nil, tostring(result)
        end

        return result
    end
    function Values.numberRange(min, max)
        if min > max then
            return nil, 'NumberRange minimum is greater than maximum'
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
            ok, result = pcall(PhysicalProperties.new, density, friction, elasticity, frictionWeight, elasticityWeight, acousticAbsorption)
        else
            ok, result = pcall(PhysicalProperties.new, density, friction, elasticity, frictionWeight, elasticityWeight)
        end
        if not ok then
            return nil, tostring(result)
        end

        return result
    end

    Values.DefaultFontFamily = 'rbxasset://fonts/families/SourceSansPro.json'

    function Values.font(family, weight, style)
        if family == nil or family == '' then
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
defs['Utilities/Diagnostics'] = function(script, require)
    local Diagnostics = {}

    Diagnostics.__index = Diagnostics

    local STAT_NAMES = {
        'InstancesCreated',
        'PropertiesAssigned',
        'PropertiesSkipped',
        'PropertiesFailed',
        'ReferencesResolved',
        'ReferencesFailed',
        'SharedStringsLoaded',
        'SharedStringsUnresolved',
        'ClassesSubstituted',
    }

    function Diagnostics.new(options)
        options = options or {}

        local statistics = {}

        for _, name in ipairs(STAT_NAMES)do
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
    function Diagnostics.format(entry)
        local where = {}

        if entry.Class then
            table.insert(where, entry.Class)
        end
        if entry.Property then
            table.insert(where, (#where > 0 and '.' or '') .. entry.Property)
        end

        local subject = table.concat(where)

        if entry.Type then
            subject = subject .. ' (' .. entry.Type .. ')'
        end

        local owner = entry.Instance or entry.Referent

        if owner then
            subject = subject .. " on '" .. tostring(owner) .. "'"
        end

        local category = entry.Category and ('[' .. entry.Category .. '] ') or ''

        if subject ~= '' then
            return category .. subject .. ': ' .. (entry.Message or '')
        end

        return category .. (entry.Message or '')
    end

    local function build(info, category, message)
        local entry = {}

        if info then
            for key, value in pairs(info)do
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
            print('[zLoader]', ...)
        end
    end
    function Diagnostics:increment(statistic, amount)
        self.Statistics[statistic] = (self.Statistics[statistic] or 0) + (amount or 1)
    end
    function Diagnostics:abort(entry)
        error('[zLoader] strict mode aborted loading: ' .. Diagnostics.format(entry), 0)
    end
    function Diagnostics:warn(info, category, message)
        local entry = build(info, category, message)

        table.insert(self.Warnings, entry)

        if self.Debug then
            warn('[zLoader] ' .. Diagnostics.format(entry))
        end

        return entry
    end
    function Diagnostics:fail(info, category, message)
        local entry = build(info, category, message)

        table.insert(self.Errors, entry)

        if self.Debug then
            warn('[zLoader] ' .. Diagnostics.format(entry))
        end
        if self.Strict then
            self:abort(entry)
        end

        return entry
    end
    function Diagnostics:skip(info, category, message)
        local entry = build(info, category, message)

        table.insert(self.SkippedProperties, entry)
        self:increment('PropertiesSkipped')
        self:log('skipped ' .. Diagnostics.format(entry))

        return entry
    end
    function Diagnostics:unsupported(info, message)
        local entry = build(info, 'UnsupportedType', message or ("no handler registered for type '" .. tostring(info and info.Type) .. "'"))

        table.insert(self.UnsupportedTypes, entry)
        self:increment('PropertiesSkipped')

        if self.Debug then
            warn('[zLoader] ' .. Diagnostics.format(entry))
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
defs['Utilities/Fields'] = function(script, require)
    local Node = require(script.Parent.Parent.XML.Node)
    local Fields = {}

    function Fields.parseNumber(text)
        if text == nil then
            return nil
        end

        local trimmed = string.gsub(text, '^%s*(.-)%s*$', '%1')

        if trimmed == '' then
            return nil
        end

        local upper = string.upper(trimmed)

        if upper == 'INF' or upper == '+INF' then
            return math.huge
        elseif upper == '-INF' then
            return -math.huge
        elseif upper == 'NAN' or upper == '-NAN' then
            return 0 / 0
        end
        if string.find(trimmed, '[xXbB_]') then
            return nil
        end

        return tonumber(trimmed)
    end
    function Fields.number(parent, tag)
        local child = Node.firstChild(parent, tag)

        if not child then
            return nil, 'missing <' .. tag .. '> component'
        end

        local value = Fields.parseNumber(Node.rawText(child))

        if value == nil then
            return nil, '<' .. tag .. "> is not a valid number ('" .. Node.trimmedText(child) .. "')"
        end

        return value, nil
    end
    function Fields.numbers(parent, tags)
        local out = {}

        for index, tag in ipairs(tags)do
            local value, err = Fields.number(parent, tag)

            if value == nil then
                return nil, err
            end

            out[index] = value
        end

        return out, nil
    end
    function Fields.numberList(node)
        local out = {}

        for token in string.gmatch(Node.rawText(node), '%S+')do
            local value = Fields.parseNumber(token)

            if value == nil then
                return nil, "invalid number '" .. token .. "'"
            end

            table.insert(out, value)
        end

        return out, nil
    end
    function Fields.packedInteger(node)
        local value = Fields.parseNumber(Node.rawText(node))

        if value == nil or value ~= math.floor(value) or value < 0 or value > 4294967295 then
            return nil, "expected an unsigned 32-bit integer, got '" .. Node.trimmedText(node) .. "'"
        end

        return value, nil
    end

    return Fields
end
defs['Utilities/Limits'] = function(script, require)
    local Limits = {}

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

    function Limits.resolve(overrides)
        local resolved = table.clone(Limits.Defaults)

        if overrides == nil then
            return resolved
        end
        if type(overrides) ~= 'table' then
            error("[zLoader] option 'Limits' must be a table, got " .. type(overrides), 0)
        end

        for key, value in pairs(overrides)do
            if Limits.Defaults[key] == nil then
                error(("[zLoader] unknown limit '%s' in option 'Limits'"):format(tostring(key)), 0)
            end
            if type(value) ~= 'number' or value ~= value or value <= 0 then
                error(("[zLoader] limit '%s' must be a positive number, got %s"):format(tostring(key), tostring(value)), 0)
            end

            resolved[key] = value
        end

        return resolved
    end

    return Limits
end
defs['XML/Document'] = function(script, require)
    local Parser = require(script.Parent.Parser)
    local Node = require(script.Parent.Node)
    local SharedStrings = require(script.Parent.Parent.Serialization.SharedStrings)
    local XMLDocument = {}

    local function adaptItem(node)
        local properties = {}
        local propertyNode = Node.firstChild(node, 'Properties')

        if propertyNode then
            for _, child in ipairs(propertyNode.children)do
                if child.tag then
                    table.insert(properties, {
                        Name = child.attrs.name,
                        Type = child.tag,
                        Node = child,
                        Line = child.line,
                    })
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

        for _, node in ipairs(nodes)do
            local item = adaptItem(node)

            table.insert(roots, item)
            table.insert(pending, item)
        end

        while#pending > 0 do
            local item = table.remove(pending)

            for _, childNode in ipairs(Node.childrenWithTag(item.Node, 'Item'))do
                local child = adaptItem(childNode)

                table.insert(item.Children, child)
                table.insert(pending, child)
            end
        end

        return roots
    end

    function XMLDocument.read(xml)
        if type(xml) ~= 'string' then
            return nil, 'input must be a string containing RBXMX XML, got ' .. type(xml)
        end

        local document, err = Parser.parse(xml)

        if not document then
            return nil, err
        end

        local root = document.children[1]

        if root.tag ~= 'roblox' then
            return nil, string.format('not an RBXMX file: root element is <%s>, expected <roblox>', tostring(root.tag))
        end

        local issues = {}
        local version = root.attrs.version

        if version ~= nil and version ~= '4' then
            table.insert(issues, {
                Severity = 'Warning',
                Message = "unexpected <roblox> version '" .. version .. "' (expected 4); loading may be incomplete",
            })
        end
        if version == nil then
            table.insert(issues, {
                Severity = 'Warning',
                Message = '<roblox> element has no version attribute',
            })
        end

        return {
            Format = 'xml',
            Document = document,
            Root = root,
            Version = version,
            Items = adaptItems(Node.childrenWithTag(root, 'Item')),
            SharedStrings = SharedStrings.parse(root),
            Issues = issues,
        }, nil
    end

    return XMLDocument
end
defs['XML/Entities'] = function(script, require)
    local Entities = {}
    local NAMED = {
        amp = '&',
        lt = '<',
        gt = '>',
        quot = '"',
        apos = "'",
    }

    local function codepointToUtf8(cp)
        if cp < 0 or cp > 0x10ffff or (cp >= 0xd800 and cp <= 0xdfff) then
            return nil
        end

        return utf8.char(cp)
    end

    function Entities.decode(text)
        if not string.find(text, '&', 1, true) then
            return text, nil
        end

        local out = {}
        local i = 1
        local n = #text

        while i <= n do
            local amp = string.find(text, '&', i, true)

            if not amp then
                table.insert(out, string.sub(text, i))

                break
            end
            if amp > i then
                table.insert(out, string.sub(text, i, amp - 1))
            end

            local semi = string.find(text, ';', amp + 1, true)
            local body = semi and string.sub(text, amp + 1, semi - 1)

            if not body or string.find(body, '[&%s]') then
                return nil, "unescaped '&' in text"
            end

            local replacement = NAMED[body]

            if not replacement then
                local hex = string.match(body, '^#[xX](%x+)$')
                local dec = string.match(body, '^#(%d+)$')
                local cp = nil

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

            i = (semi) + 1
        end

        return table.concat(out), nil
    end
    function Entities.encode(text)
        return (string.gsub(text, '[&<>"\']', function(c)
            if c == '&' then
                return '&amp;'
            elseif c == '<' then
                return '&lt;'
            elseif c == '>' then
                return '&gt;'
            elseif c == '"' then
                return '&quot;'
            else
                return '&apos;'
            end
        end))
    end

    return Entities
end
defs['XML/Node'] = function(script, require)
    local Node = {}

    Node.EMPTY_ATTRS = ((table.freeze({})))
    Node.EMPTY_CHILDREN = ((table.freeze({})))

    function Node.element(tag, attrs, line)
        return {
            tag = tag,
            attrs = attrs or Node.EMPTY_ATTRS,
            children = {},
            line = line,
        }
    end
    function Node.text(text, line)
        return {
            tag = nil,
            attrs = Node.EMPTY_ATTRS,
            children = Node.EMPTY_CHILDREN,
            text = text,
            line = line,
        }
    end
    function Node.isText(node)
        return node.tag == nil
    end
    function Node.firstChild(node, tag)
        for _, child in ipairs(node.children)do
            if child.tag == tag then
                return child
            end
        end

        return nil
    end
    function Node.childrenWithTag(node, tag)
        local out = {}

        for _, child in ipairs(node.children)do
            if child.tag == tag then
                table.insert(out, child)
            end
        end

        return out
    end
    function Node.rawText(node)
        local children = node.children
        local count = #children

        if count == 0 then
            return ''
        elseif count == 1 then
            local only = children[1]

            if only.tag == nil and only.text then
                return only.text
            end

            return ''
        end

        local parts = {}

        for _, child in ipairs(children)do
            if child.tag == nil and child.text then
                table.insert(parts, child.text)
            end
        end

        return table.concat(parts)
    end
    function Node.trimmedText(node)
        return (string.gsub(Node.rawText(node), '^%s*(.-)%s*$', '%1'))
    end
    function Node.childText(node, tag)
        local child = Node.firstChild(node, tag)

        if child then
            return Node.trimmedText(child)
        end

        return nil
    end

    return Node
end
defs['XML/Parser'] = function(script, require)
    local Entities = require(script.Parent.Entities)
    local Node = require(script.Parent.Node)
    local Parser = {}

    local function readName(source, position, limit)
        if position >= limit then
            return nil, position
        end

        local _, last = string.find(source, '^[A-Za-z_:][A-Za-z0-9_:%.%-]*', position)

        if not last then
            return nil, position
        end
        if last >= limit then
            last = limit - 1
        end

        return string.sub(source, position, last), last + 1
    end
    local function skipWhitespace(source, position, limit)
        if position >= limit then
            return position
        end

        local _, last = string.find(source, '^[ \t\r\n]*', position)
        local nextPosition = (last) + 1

        if nextPosition > limit then
            return limit
        end

        return nextPosition
    end
    local function fail(line, message)
        return nil, string.format('XML error at line %d: %s', line, message)
    end
    local function lineAtRange(source, first, position, baseLine)
        local line = baseLine
        local cursor = first

        while true do
            local nl = string.find(source, '\n', cursor, true)

            if not nl or nl >= position then
                break
            end

            line = line + 1
            cursor = nl + 1
        end

        return line
    end
    local function parseAttributes(source, position, finish, tagStart, tagLine)
        local attrs = nil
        local i = position

        local function attributeError(at, message)
            return nil, string.format('XML error at line %d: %s', lineAtRange(source, tagStart, at, tagLine), message)
        end

        while true do
            i = skipWhitespace(source, i, finish)

            if i >= finish then
                break
            end

            local name, nameEnd = readName(source, i, finish)

            if not name then
                return attributeError(i, 'invalid attribute name')
            end

            i = nameEnd
            i = skipWhitespace(source, i, finish)

            if i >= finish or string.byte(source, i) ~= 61 then
                return attributeError(i, string.format("attribute '%s' has no value", name))
            end

            i = i + 1
            i = skipWhitespace(source, i, finish)

            local quoteByte = string.byte(source, i)

            if quoteByte ~= 34 and quoteByte ~= 39 then
                return attributeError(i, string.format("attribute '%s' value must be quoted", name))
            end

            local quote = quoteByte == 34 and '"' or "'"
            local close = string.find(source, quote, i + 1, true)

            if not close or close >= finish then
                return attributeError(i, string.format("unterminated value for attribute '%s'", name))
            end

            local lessThan = string.find(source, '<', i + 1, true)

            if lessThan and lessThan < close then
                return attributeError(i, string.format("'<' is not allowed in attribute '%s'", name))
            end

            local raw = string.sub(source, i + 1, close - 1)
            local value, err = Entities.decode(raw)

            if not value then
                return attributeError(i, string.format("attribute '%s': %s", name, err or 'bad entity'))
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
    local function findTagEnd(source, position)
        local i = position
        local n = #source
        local quote = nil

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

            i = i + 1
        end

        return nil
    end
    local function findDoctypeEnd(source, position)
        local i = position
        local n = #source
        local quote = nil
        local bracketDepth = 0

        while i <= n do
            local __DARKLUA_CONTINUE_119 = false

            repeat
                local byte = string.byte(source, i)

                if quote then
                    if byte == quote then
                        quote = nil
                    end
                elseif byte == 34 or byte == 39 then
                    quote = byte
                elseif byte == 60 and string.sub(source, i, i + 3) == '<!--' then
                    local close = string.find(source, '-->', i + 4, true)

                    if not close then
                        return nil
                    end

                    i = close + 3
                    __DARKLUA_CONTINUE_119 = true

                    break
                elseif byte == 91 then
                    bracketDepth = bracketDepth + 1
                elseif byte == 93 and bracketDepth > 0 then
                    bracketDepth = bracketDepth - 1
                elseif byte == 62 and bracketDepth == 0 then
                    return i
                end

                i = i + 1
                __DARKLUA_CONTINUE_119 = true
            until true

            if not __DARKLUA_CONTINUE_119 then
                break
            end
        end

        return nil
    end
    local function stripInsignificantWhitespace(node)
        local children = node.children
        local hasElement, hasBlank = false, false

        for _, child in ipairs(children)do
            if child.tag ~= nil then
                hasElement = true
            elseif not child.cdata and not string.find(child.text or '', '%S') then
                hasBlank = true
            end
        end

        if not (hasElement and hasBlank) then
            return
        end

        local kept = {}

        for _, child in ipairs(children)do
            if child.tag ~= nil or child.cdata or string.find(child.text or '', '%S') then
                table.insert(kept, child)
            end
        end

        node.children = kept
    end

    function Parser.parse(source)
        if type(source) ~= 'string' then
            return nil, 'XML error: input must be a string'
        end
        if string.sub(source, 1, 3) == '\u{feff}' then
            source = string.sub(source, 4)
        end

        local document = Node.element('#document', nil, 1)
        local stack = {document}
        local elementSeen = {}
        local i = 1
        local n = #source
        local line = 1

        local function advance(to)
            local cursor = i

            while true do
                local nl = string.find(source, '\n', cursor, true)

                if not nl or nl >= to then
                    break
                end

                line = line + 1
                cursor = nl + 1
            end

            i = to
        end

        while i <= n do
            local __DARKLUA_CONTINUE_123 = false

            repeat
                local top = stack[#stack]
                local lt = string.find(source, '<', i, true)

                if lt ~= i then
                    local stop = (lt or (n + 1)) - 1
                    local raw = string.sub(source, i, stop)

                    if #stack == 1 then
                        if not string.match(raw, '^%s*$') then
                            return fail(line, 'text outside of the root element')
                        end
                    elseif elementSeen[#stack] and not string.find(raw, '%S') then
                    else
                        local text, err = Entities.decode(raw)

                        if not text then
                            return fail(line, err or 'bad entity')
                        end

                        table.insert(top.children, Node.text(text, line))
                    end

                    advance(stop + 1)

                    __DARKLUA_CONTINUE_123 = true

                    break
                end

                local b2 = string.byte(source, i + 1)
                local b3 = string.byte(source, i + 2)

                if string.sub(source, i, i + 3) == '<!--' then
                    local close = string.find(source, '-->', i + 4, true)

                    if not close then
                        return fail(line, 'unterminated comment')
                    end

                    advance(close + 3)
                elseif string.sub(source, i, i + 8) == '<![CDATA[' then
                    if #stack == 1 then
                        return fail(line, 'CDATA outside of the root element')
                    end

                    local close = string.find(source, ']]>', i + 9, true)

                    if not close then
                        return fail(line, 'unterminated CDATA section')
                    end

                    local textNode = Node.text(string.sub(source, i + 9, close - 1), line)

                    textNode.cdata = true

                    table.insert(top.children, textNode)
                    advance(close + 3)
                elseif b2 == 63 then
                    local close = string.find(source, '?>', i + 2, true)

                    if not close then
                        return fail(line, 'unterminated processing instruction')
                    end

                    advance(close + 2)
                elseif string.sub(source, i, i + 8) == '<!DOCTYPE' then
                    local close = findDoctypeEnd(source, i + 9)

                    if not close then
                        return fail(line, 'unterminated DOCTYPE')
                    end

                    advance(close + 1)
                elseif b2 == 47 then
                    local name, nameEnd = readName(source, i + 2, n + 1)

                    if not name then
                        return fail(line, 'malformed closing tag')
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
                        return fail(line, string.format(
[[mismatched closing tag: expected '</%s>' (opened at line %d) but found '</%s>']], top.tag, top.line or 0, name))
                    end

                    stripInsignificantWhitespace(top)

                    elementSeen[#stack] = nil
                    stack[#stack] = nil

                    advance(closeEnd + 1)
                else
                    local name, nameEnd = readName(source, i + 1, n + 1)

                    if not name then
                        return fail(line, 'invalid tag name')
                    end

                    local tagEnd = findTagEnd(source, nameEnd)

                    if not tagEnd then
                        return fail(line, "unterminated tag '<" .. name .. "'")
                    end

                    local selfClosing = string.byte(source, tagEnd - 1) == 47
                    local attrEnd = (selfClosing and {
                        (tagEnd - 1),
                    } or {tagEnd})[1]
                    local attrs, err = parseAttributes(source, nameEnd, attrEnd, i, line)

                    if not attrs then
                        return nil, err
                    end
                    if #stack == 1 and #document.children > 0 then
                        return fail(line, 'multiple root elements')
                    end

                    local element = Node.element(name, attrs, line)

                    table.insert(top.children, element)

                    elementSeen[#stack] = true

                    if not selfClosing then
                        table.insert(stack, element)
                    end

                    advance(tagEnd + 1)
                end

                __DARKLUA_CONTINUE_123 = true
            until true

            if not __DARKLUA_CONTINUE_123 then
                break
            end
        end

        if #stack > 1 then
            local open = stack[#stack]

            return nil, string.format(
[[XML error: element '<%s>' opened at line %d was never closed]], open.tag, open.line or 0)
        end
        if #document.children == 0 then
            return nil, 'XML error: document is empty'
        end

        return document, nil
    end

    return Parser
end
defs['VM'] = function(script, require)
    local PROTO_CONVERT = true
    local DEPENDENCIES = {
        'FiOne',
        'LuaK',
        'LuaP',
        'LuaU',
        'LuaX',
        'LuaY',
        'LuaZ',
        'VirtualEnv',
    }
    local luaX = require(script and script.LuaX or 'LuaX')
    local luaY = require(script and script.LuaY or 'LuaY')
    local luaZ = require(script and script.LuaZ or 'LuaZ')
    local luaU = require(script and script.LuaU or 'LuaU')
    local fiOne = require(script and script.FiOne or 'FiOne')
    local getvenv = require(script and script.VirtualEnv or 'VirtualEnv')

    local function to1BasedIndex(tbl)
        local tbl = table.move(tbl, 0, #tbl + (tbl[0] and 1 or 0), 1)

        tbl[0] = nil

        return tbl
    end
    local function protoConvert(proto, opRemap, opType, opMode)
        local const = table.create(#proto.k + 1)

        proto.code, proto.lines, proto.subs = to1BasedIndex(proto.code), to1BasedIndex(proto.lineinfo), to1BasedIndex(proto.p)
        proto.lineinfo, proto.p = nil, nil
        proto.max_stack, proto.maxstacksize = proto.maxstacksize, nil
        proto.num_param, proto.numparams = proto.numparams, nil
        proto.num_upval, proto.sizeupvalues = proto.sizeupvalues, nil
        proto.sizecode, proto.sizek, proto.sizelineinfo, proto.sizelocvars, proto.sizep, proto.nups = nil, nil, nil, nil, nil, nil

        for i, v in to1BasedIndex(proto.k)do
            const[i] = v.value
        end

        proto.const, proto.k = const, nil

        for i, v in pairs(proto.code) do
            local op = v.OP

            v.op, v.OP = opRemap[op], nil

            local regType = opType[op]
            local mode = opMode[op]

            if regType == 'ABC' then
                v.is_KB = mode.b == 'OpArgK' and v.B > 0xff
                v.is_KC = mode.c == 'OpArgK' and v.C > 0xff

                if op == 10 then
                    local e = bit32.band(bit32.rshift(v.B, 3), 31)

                    if e == 0 then
                        v.const = v.B
                    else
                        v.const = bit32.lshift(bit32.band(v.B, 7) + 8, e - 1)
                    end
                end
            elseif regType == 'ABx' then
                v.is_K = mode.b == 'OpArgK'
            elseif regType == 'AsBx' then
                v.sBx, v.Bx = v.Bx - 131071, nil
            end
            if v.is_K then
                v.const = proto.const[v.Bx + 1]
            else
                if v.is_KB then
                    v.const_B = proto.const[v.B - 0xff]
                end
                if v.is_KC then
                    v.const_C = proto.const[v.C - 0xff]
                end
            end
        end
        for _, v in pairs(proto.subs) do
            protoConvert(v, opRemap, opType, opMode)
        end
    end

    luaX:init()

    script = nil

    local LuaState = {}

    return function(str, env)
        local f, writer, buff
        local name = (env and type(env.script) == 'userdata') and env.script:GetFullName()
        local ran, error = xpcall(function()
            local zio = assert(luaZ:init(luaZ:make_getS(str), nil), 'Failed to get buffered stream')
            local func = luaY:parser(LuaState, zio, nil, name or '::Adonis::Loadstring::')

            if PROTO_CONVERT and env ~= 'LuaC' then
                protoConvert(func, fiOne.OPCODE_RM, fiOne.OPCODE_T, fiOne.OPCODE_M)

                f = fiOne.wrap_state(func, env or getvenv())
            else
                writer, buff = luaU:make_setS()

                luaU:dump(LuaState, func, writer, buff)

                f = fiOne.wrap_state(fiOne.bc_to_state(buff.data), env ~= 'LuaC' and env or getvenv())
            end
        end, function(err)
            return string.format(
[[%s

--- Loadstring Stacktrace Begin --- 
%s
--- Loadstring Stacktrace End --- 
]], tostring(err), tostring(debug.traceback('', 2)))
        end)

        if ran then
            return f, buff and buff.data
        else
            return nil, error
        end
    end
end
defs['VM/LuaK'] = function(script, require)
    local luaY
    local luaK = {}
    local luaP = require(script.Parent.LuaP)
    local luaX = require(script.Parent.LuaX)

    luaK.MAXSTACK = 250

    function luaK:ttisnumber(o)
        if o then
            return type(o.value) == 'number'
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
    function luaK:numpow(a, b)
        return a ^ b
    end
    function luaK:numunm(a)
        return -a
    end
    function luaK:numisnan(a)
        return not a == a
    end

    luaK.NO_JUMP = -1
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
    luaK.UnOpr = {
        OPR_MINUS = 0,
        OPR_NOT = 1,
        OPR_LEN = 2,
        OPR_NOUNOPR = 3,
    }

    function luaK:getcode(fs, e)
        return fs.f.code[e.info]
    end
    function luaK:codeAsBx(fs, o, A, sBx)
        return self:codeABx(fs, o, A, sBx + luaP.MAXARG_sBx)
    end
    function luaK:setmultret(fs, e)
        self:setreturns(fs, e, luaY.LUA_MULTRET)
    end
    function luaK:hasjumps(e)
        return e.t ~= e.f
    end
    function luaK:isnumeral(e)
        return e.k == 'VKNUM' and e.t == self.NO_JUMP and e.f == self.NO_JUMP
    end
    function luaK:_nil(fs, from, n)
        if fs.pc > fs.lasttarget then
            if fs.pc == 0 then
                if from >= fs.nactvar then
                    return
                end
            else
                local previous = fs.f.code[fs.pc - 1]

                if luaP:GET_OPCODE(previous) == 'OP_LOADNIL' then
                    local pfrom = luaP:GETARG_A(previous)
                    local pto = luaP:GETARG_B(previous)

                    if pfrom <= from and from <= pto + 1 then
                        if from + n - 1 > pto then
                            luaP:SETARG_B(previous, from + n - 1)
                        end

                        return
                    end
                end
            end
        end

        self:codeABC(fs, 'OP_LOADNIL', from, from + n - 1, 0)
    end
    function luaK:jump(fs)
        local jpc = fs.jpc

        fs.jpc = self.NO_JUMP

        local j = self:codeAsBx(fs, 'OP_JMP', 0, self.NO_JUMP)

        j = self:concat(fs, j, jpc)

        return j
    end
    function luaK:ret(fs, first, nret)
        self:codeABC(fs, 'OP_RETURN', first, nret + 1, 0)
    end
    function luaK:condjump(fs, op, A, B, C)
        self:codeABC(fs, op, A, B, C)

        return self:jump(fs)
    end
    function luaK:fixjump(fs, pc, dest)
        local jmp = fs.f.code[pc]
        local offset = dest - (pc + 1)

        assert(dest ~= self.NO_JUMP)

        if math.abs(offset) > luaP.MAXARG_sBx then
            luaX:syntaxerror(fs.ls, 'control structure too long')
        end

        luaP:SETARG_sBx(jmp, offset)
    end
    function luaK:getlabel(fs)
        fs.lasttarget = fs.pc

        return fs.pc
    end
    function luaK:getjump(fs, pc)
        local offset = luaP:GETARG_sBx(fs.f.code[pc])

        if offset == self.NO_JUMP then
            return self.NO_JUMP
        else
            return (pc + 1) + offset
        end
    end
    function luaK:getjumpcontrol(fs, pc)
        local pi = fs.f.code[pc]
        local ppi = fs.f.code[pc - 1]

        if pc >= 1 and luaP:testTMode(luaP:GET_OPCODE(ppi)) ~= 0 then
            return ppi
        else
            return pi
        end
    end
    function luaK:need_value(fs, list)
        while list ~= self.NO_JUMP do
            local i = self:getjumpcontrol(fs, list)

            if luaP:GET_OPCODE(i) ~= 'OP_TESTSET' then
                return true
            end

            list = self:getjump(fs, list)
        end

        return false
    end
    function luaK:patchtestreg(fs, node, reg)
        local i = self:getjumpcontrol(fs, node)

        if luaP:GET_OPCODE(i) ~= 'OP_TESTSET' then
            return false
        end
        if reg ~= luaP.NO_REG and reg ~= luaP:GETARG_B(i) then
            luaP:SETARG_A(i, reg)
        else
            luaP:SET_OPCODE(i, 'OP_TEST')

            local b = luaP:GETARG_B(i)

            luaP:SETARG_A(i, b)
            luaP:SETARG_B(i, 0)
        end

        return true
    end
    function luaK:removevalues(fs, list)
        while list ~= self.NO_JUMP do
            self:patchtestreg(fs, list, luaP.NO_REG)

            list = self:getjump(fs, list)
        end
    end
    function luaK:patchlistaux(fs, list, vtarget, reg, dtarget)
        while list ~= self.NO_JUMP do
            local _next = self:getjump(fs, list)

            if self:patchtestreg(fs, list, reg) then
                self:fixjump(fs, list, vtarget)
            else
                self:fixjump(fs, list, dtarget)
            end

            list = _next
        end
    end
    function luaK:dischargejpc(fs)
        self:patchlistaux(fs, fs.jpc, fs.pc, luaP.NO_REG, fs.pc)

        fs.jpc = self.NO_JUMP
    end
    function luaK:patchlist(fs, list, target)
        if target == fs.pc then
            self:patchtohere(fs, list)
        else
            assert(target < fs.pc)
            self:patchlistaux(fs, list, target, luaP.NO_REG, target)
        end
    end
    function luaK:patchtohere(fs, list)
        self:getlabel(fs)

        fs.jpc = self:concat(fs, fs.jpc, list)
    end
    function luaK:concat(fs, l1, l2)
        if l2 == self.NO_JUMP then
            return l1
        elseif l1 == self.NO_JUMP then
            return l2
        else
            local list = l1
            local _next = self:getjump(fs, list)

            while _next ~= self.NO_JUMP do
                list = _next
                _next = self:getjump(fs, list)
            end

            self:fixjump(fs, list, l2)
        end

        return l1
    end
    function luaK:checkstack(fs, n)
        local newstack = fs.freereg + n

        if newstack > fs.f.maxstacksize then
            if newstack >= self.MAXSTACK then
                luaX:syntaxerror(fs.ls, 'function or expression too complex')
            end

            fs.f.maxstacksize = newstack
        end
    end
    function luaK:reserveregs(fs, n)
        self:checkstack(fs, n)

        fs.freereg = fs.freereg + n
    end
    function luaK:freereg(fs, reg)
        if not luaP:ISK(reg) and reg >= fs.nactvar then
            fs.freereg = fs.freereg - 1

            assert(reg == fs.freereg)
        end
    end
    function luaK:freeexp(fs, e)
        if e.k == 'VNONRELOC' then
            self:freereg(fs, e.info)
        end
    end
    function luaK:addk(fs, k, v)
        local L = fs.L
        local idx = fs.h[k.value]
        local f = fs.f

        if self:ttisnumber(idx) then
            return self:nvalue(idx)
        else
            idx = {}

            self:setnvalue(idx, fs.nk)

            fs.h[k.value] = idx

            luaY:growvector(L, f.k, fs.nk, f.sizek, nil, luaP.MAXARG_Bx, 'constant table overflow')

            f.k[fs.nk] = v

            local nk = fs.nk

            fs.nk = fs.nk + 1

            return nk
        end
    end
    function luaK:stringK(fs, s)
        local o = {}

        self:setsvalue(o, s)

        return self:addk(fs, o, o)
    end
    function luaK:numberK(fs, r)
        local o = {}

        self:setnvalue(o, r)

        return self:addk(fs, o, o)
    end
    function luaK:boolK(fs, b)
        local o = {}

        self:setbvalue(o, b)

        return self:addk(fs, o, o)
    end
    function luaK:nilK(fs)
        local k, v = {}, {}

        self:setnilvalue(v)
        self:sethvalue(k, fs.h)

        return self:addk(fs, k, v)
    end
    function luaK:setreturns(fs, e, nresults)
        if e.k == 'VCALL' then
            luaP:SETARG_C(self:getcode(fs, e), nresults + 1)
        elseif e.k == 'VVARARG' then
            luaP:SETARG_B(self:getcode(fs, e), nresults + 1)
            luaP:SETARG_A(self:getcode(fs, e), fs.freereg)
            luaK:reserveregs(fs, 1)
        end
    end
    function luaK:setoneret(fs, e)
        if e.k == 'VCALL' then
            e.k = 'VNONRELOC'
            e.info = luaP:GETARG_A(self:getcode(fs, e))
        elseif e.k == 'VVARARG' then
            luaP:SETARG_B(self:getcode(fs, e), 2)

            e.k = 'VRELOCABLE'
        end
    end
    function luaK:dischargevars(fs, e)
        local k = e.k

        if k == 'VLOCAL' then
            e.k = 'VNONRELOC'
        elseif k == 'VUPVAL' then
            e.info = self:codeABC(fs, 'OP_GETUPVAL', 0, e.info, 0)
            e.k = 'VRELOCABLE'
        elseif k == 'VGLOBAL' then
            e.info = self:codeABx(fs, 'OP_GETGLOBAL', 0, e.info)
            e.k = 'VRELOCABLE'
        elseif k == 'VINDEXED' then
            self:freereg(fs, e.aux)
            self:freereg(fs, e.info)

            e.info = self:codeABC(fs, 'OP_GETTABLE', 0, e.info, e.aux)
            e.k = 'VRELOCABLE'
        elseif k == 'VVARARG' or k == 'VCALL' then
            self:setoneret(fs, e)
        else
        end
    end
    function luaK:code_label(fs, A, b, jump)
        self:getlabel(fs)

        return self:codeABC(fs, 'OP_LOADBOOL', A, b, jump)
    end
    function luaK:discharge2reg(fs, e, reg)
        self:dischargevars(fs, e)

        local k = e.k

        if k == 'VNIL' then
            self:_nil(fs, reg, 1)
        elseif k == 'VFALSE' or k == 'VTRUE' then
            self:codeABC(fs, 'OP_LOADBOOL', reg, (e.k == 'VTRUE') and 1 or 0, 0)
        elseif k == 'VK' then
            self:codeABx(fs, 'OP_LOADK', reg, e.info)
        elseif k == 'VKNUM' then
            self:codeABx(fs, 'OP_LOADK', reg, self:numberK(fs, e.nval))
        elseif k == 'VRELOCABLE' then
            local pc = self:getcode(fs, e)

            luaP:SETARG_A(pc, reg)
        elseif k == 'VNONRELOC' then
            if reg ~= e.info then
                self:codeABC(fs, 'OP_MOVE', reg, e.info, 0)
            end
        else
            assert(e.k == 'VVOID' or e.k == 'VJMP')

            return
        end

        e.info = reg
        e.k = 'VNONRELOC'
    end
    function luaK:discharge2anyreg(fs, e)
        if e.k ~= 'VNONRELOC' then
            self:reserveregs(fs, 1)
            self:discharge2reg(fs, e, fs.freereg - 1)
        end
    end
    function luaK:exp2reg(fs, e, reg)
        self:discharge2reg(fs, e, reg)

        if e.k == 'VJMP' then
            e.t = self:concat(fs, e.t, e.info)
        end
        if self:hasjumps(e) then
            local final
            local p_f = self.NO_JUMP
            local p_t = self.NO_JUMP

            if self:need_value(fs, e.t) or self:need_value(fs, e.f) then
                local fj = (e.k == 'VJMP') and self.NO_JUMP or self:jump(fs)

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
        e.k = 'VNONRELOC'
    end
    function luaK:exp2nextreg(fs, e)
        self:dischargevars(fs, e)
        self:freeexp(fs, e)
        self:reserveregs(fs, 1)
        self:exp2reg(fs, e, fs.freereg - 1)
    end
    function luaK:exp2anyreg(fs, e)
        self:dischargevars(fs, e)

        if e.k == 'VNONRELOC' then
            if not self:hasjumps(e) then
                return e.info
            end
            if e.info >= fs.nactvar then
                self:exp2reg(fs, e, e.info)

                return e.info
            end
        end

        self:exp2nextreg(fs, e)

        return e.info
    end
    function luaK:exp2val(fs, e)
        if self:hasjumps(e) then
            self:exp2anyreg(fs, e)
        else
            self:dischargevars(fs, e)
        end
    end
    function luaK:exp2RK(fs, e)
        self:exp2val(fs, e)

        local k = e.k

        if k == 'VKNUM' or k == 'VTRUE' or k == 'VFALSE' or k == 'VNIL' then
            if fs.nk <= luaP.MAXINDEXRK then
                if e.k == 'VNIL' then
                    e.info = self:nilK(fs)
                else
                    e.info = (e.k == 'VKNUM') and self:numberK(fs, e.nval) or self:boolK(fs, e.k == 'VTRUE')
                end

                e.k = 'VK'

                return luaP:RKASK(e.info)
            end
        elseif k == 'VK' then
            if e.info <= luaP.MAXINDEXRK then
                return luaP:RKASK(e.info)
            end
        else
        end

        return self:exp2anyreg(fs, e)
    end
    function luaK:storevar(fs, var, ex)
        local k = var.k

        if k == 'VLOCAL' then
            self:freeexp(fs, ex)
            self:exp2reg(fs, ex, var.info)

            return
        elseif k == 'VUPVAL' then
            local e = self:exp2anyreg(fs, ex)

            self:codeABC(fs, 'OP_SETUPVAL', e, var.info, 0)
        elseif k == 'VGLOBAL' then
            local e = self:exp2anyreg(fs, ex)

            self:codeABx(fs, 'OP_SETGLOBAL', e, var.info)
        elseif k == 'VINDEXED' then
            local e = self:exp2RK(fs, ex)

            self:codeABC(fs, 'OP_SETTABLE', var.info, var.aux, e)
        else
            assert(0)
        end

        self:freeexp(fs, ex)
    end
    function luaK:_self(fs, e, key)
        self:exp2anyreg(fs, e)
        self:freeexp(fs, e)

        local func = fs.freereg

        self:reserveregs(fs, 2)
        self:codeABC(fs, 'OP_SELF', func, e.info, self:exp2RK(fs, key))
        self:freeexp(fs, key)

        e.info = func
        e.k = 'VNONRELOC'
    end
    function luaK:invertjump(fs, e)
        local pc = self:getjumpcontrol(fs, e.info)

        assert(luaP:testTMode(luaP:GET_OPCODE(pc)) ~= 0 and luaP:GET_OPCODE(pc) ~= 'OP_TESTSET' and luaP:GET_OPCODE(pc) ~= 'OP_TEST')
        luaP:SETARG_A(pc, (luaP:GETARG_A(pc) == 0) and 1 or 0)
    end
    function luaK:jumponcond(fs, e, cond)
        if e.k == 'VRELOCABLE' then
            local ie = self:getcode(fs, e)

            if luaP:GET_OPCODE(ie) == 'OP_NOT' then
                fs.pc = fs.pc - 1

                return self:condjump(fs, 'OP_TEST', luaP:GETARG_B(ie), 0, cond and 0 or 1)
            end
        end

        self:discharge2anyreg(fs, e)
        self:freeexp(fs, e)

        return self:condjump(fs, 'OP_TESTSET', luaP.NO_REG, e.info, cond and 1 or 0)
    end
    function luaK:goiftrue(fs, e)
        local pc

        self:dischargevars(fs, e)

        local k = e.k

        if k == 'VK' or k == 'VKNUM' or k == 'VTRUE' then
            pc = self.NO_JUMP
        elseif k == 'VFALSE' then
            pc = self:jump(fs)
        elseif k == 'VJMP' then
            self:invertjump(fs, e)

            pc = e.info
        else
            pc = self:jumponcond(fs, e, false)
        end

        e.f = self:concat(fs, e.f, pc)

        self:patchtohere(fs, e.t)

        e.t = self.NO_JUMP
    end
    function luaK:goiffalse(fs, e)
        local pc

        self:dischargevars(fs, e)

        local k = e.k

        if k == 'VNIL' or k == 'VFALSE' then
            pc = self.NO_JUMP
        elseif k == 'VTRUE' then
            pc = self:jump(fs)
        elseif k == 'VJMP' then
            pc = e.info
        else
            pc = self:jumponcond(fs, e, true)
        end

        e.t = self:concat(fs, e.t, pc)

        self:patchtohere(fs, e.f)

        e.f = self.NO_JUMP
    end
    function luaK:codenot(fs, e)
        self:dischargevars(fs, e)

        local k = e.k

        if k == 'VNIL' or k == 'VFALSE' then
            e.k = 'VTRUE'
        elseif k == 'VK' or k == 'VKNUM' or k == 'VTRUE' then
            e.k = 'VFALSE'
        elseif k == 'VJMP' then
            self:invertjump(fs, e)
        elseif k == 'VRELOCABLE' or k == 'VNONRELOC' then
            self:discharge2anyreg(fs, e)
            self:freeexp(fs, e)

            e.info = self:codeABC(fs, 'OP_NOT', 0, e.info, 0)
            e.k = 'VRELOCABLE'
        else
            assert(0)
        end

        e.f, e.t = e.t, e.f

        self:removevalues(fs, e.f)
        self:removevalues(fs, e.t)
    end
    function luaK:indexed(fs, t, k)
        t.aux = self:exp2RK(fs, k)
        t.k = 'VINDEXED'
    end
    function luaK:constfolding(op, e1, e2)
        local r

        if not self:isnumeral(e1) or not self:isnumeral(e2) then
            return false
        end

        local v1 = e1.nval
        local v2 = e2.nval

        if op == 'OP_ADD' then
            r = self:numadd(v1, v2)
        elseif op == 'OP_SUB' then
            r = self:numsub(v1, v2)
        elseif op == 'OP_MUL' then
            r = self:nummul(v1, v2)
        elseif op == 'OP_DIV' then
            if v2 == 0 then
                return false
            end

            r = self:numdiv(v1, v2)
        elseif op == 'OP_MOD' then
            if v2 == 0 then
                return false
            end

            r = self:nummod(v1, v2)
        elseif op == 'OP_POW' then
            r = self:numpow(v1, v2)
        elseif op == 'OP_UNM' then
            r = self:numunm(v1)
        elseif op == 'OP_LEN' then
            return false
        else
            assert(0)

            r = 0
        end
        if self:numisnan(r) then
            return false
        end

        e1.nval = r

        return true
    end
    function luaK:codearith(fs, op, e1, e2)
        if self:constfolding(op, e1, e2) then
            return
        else
            local o2 = (op ~= 'OP_UNM' and op ~= 'OP_LEN') and self:exp2RK(fs, e2) or 0
            local o1 = self:exp2RK(fs, e1)

            if o1 > o2 then
                self:freeexp(fs, e1)
                self:freeexp(fs, e2)
            else
                self:freeexp(fs, e2)
                self:freeexp(fs, e1)
            end

            e1.info = self:codeABC(fs, op, 0, o1, o2)
            e1.k = 'VRELOCABLE'
        end
    end
    function luaK:codecomp(fs, op, cond, e1, e2)
        local o1 = self:exp2RK(fs, e1)
        local o2 = self:exp2RK(fs, e2)

        self:freeexp(fs, e2)
        self:freeexp(fs, e1)

        if cond == 0 and op ~= 'OP_EQ' then
            o1, o2 = o2, o1
            cond = 1
        end

        e1.info = self:condjump(fs, op, cond, o1, o2)
        e1.k = 'VJMP'
    end
    function luaK:prefix(fs, op, e)
        local e2 = {}

        e2.t, e2.f = self.NO_JUMP, self.NO_JUMP
        e2.k = 'VKNUM'
        e2.nval = 0

        if op == 'OPR_MINUS' then
            if not self:isnumeral(e) then
                self:exp2anyreg(fs, e)
            end

            self:codearith(fs, 'OP_UNM', e, e2)
        elseif op == 'OPR_NOT' then
            self:codenot(fs, e)
        elseif op == 'OPR_LEN' then
            self:exp2anyreg(fs, e)
            self:codearith(fs, 'OP_LEN', e, e2)
        else
            assert(0)
        end
    end
    function luaK:infix(fs, op, v)
        if op == 'OPR_AND' then
            self:goiftrue(fs, v)
        elseif op == 'OPR_OR' then
            self:goiffalse(fs, v)
        elseif op == 'OPR_CONCAT' then
            self:exp2nextreg(fs, v)
        elseif op == 'OPR_ADD' or op == 'OPR_SUB' or op == 'OPR_MUL' or op == 'OPR_DIV' or op == 'OPR_MOD' or op == 'OPR_POW' then
            if not self:isnumeral(v) then
                self:exp2RK(fs, v)
            end
        else
            self:exp2RK(fs, v)
        end
    end

    luaK.arith_op = {
        OPR_ADD = 'OP_ADD',
        OPR_SUB = 'OP_SUB',
        OPR_MUL = 'OP_MUL',
        OPR_DIV = 'OP_DIV',
        OPR_MOD = 'OP_MOD',
        OPR_POW = 'OP_POW',
    }
    luaK.comp_op = {
        OPR_EQ = 'OP_EQ',
        OPR_NE = 'OP_EQ',
        OPR_LT = 'OP_LT',
        OPR_LE = 'OP_LE',
        OPR_GT = 'OP_LT',
        OPR_GE = 'OP_LE',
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
        local function copyexp(e1, e2)
            e1.k = e2.k
            e1.info = e2.info
            e1.aux = e2.aux
            e1.nval = e2.nval
            e1.t = e2.t
            e1.f = e2.f
        end

        if op == 'OPR_AND' then
            assert(e1.t == self.NO_JUMP)
            self:dischargevars(fs, e2)

            e2.f = self:concat(fs, e2.f, e1.f)

            copyexp(e1, e2)
        elseif op == 'OPR_OR' then
            assert(e1.f == self.NO_JUMP)
            self:dischargevars(fs, e2)

            e2.t = self:concat(fs, e2.t, e1.t)

            copyexp(e1, e2)
        elseif op == 'OPR_CONCAT' then
            self:exp2val(fs, e2)

            if e2.k == 'VRELOCABLE' and luaP:GET_OPCODE(self:getcode(fs, e2)) == 'OP_CONCAT' then
                assert(e1.info == luaP:GETARG_B(self:getcode(fs, e2)) - 1)
                self:freeexp(fs, e1)
                luaP:SETARG_B(self:getcode(fs, e2), e1.info)

                e1.k = 'VRELOCABLE'
                e1.info = e2.info
            else
                self:exp2nextreg(fs, e2)
                self:codearith(fs, 'OP_CONCAT', e1, e2)
            end
        else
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
            end
        end
    end
    function luaK:fixline(fs, line)
        fs.f.lineinfo[fs.pc - 1] = line
    end
    function luaK:code(fs, i, line)
        local f = fs.f

        self:dischargejpc(fs)
        luaY:growvector(fs.L, f.code, fs.pc, f.sizecode, nil, luaY.MAX_INT, 'code size overflow')

        f.code[fs.pc] = i

        luaY:growvector(fs.L, f.lineinfo, fs.pc, f.sizelineinfo, nil, luaY.MAX_INT, 'code size overflow')

        f.lineinfo[fs.pc] = line

        local pc = fs.pc

        fs.pc = fs.pc + 1

        return pc
    end
    function luaK:codeABC(fs, o, a, b, c)
        assert(luaP:getOpMode(o) == luaP.OpMode.iABC)
        assert(luaP:getBMode(o) ~= luaP.OpArgMask.OpArgN or b == 0)
        assert(luaP:getCMode(o) ~= luaP.OpArgMask.OpArgN or c == 0)

        return self:code(fs, luaP:CREATE_ABC(o, a, b, c), fs.ls.lastline)
    end
    function luaK:codeABx(fs, o, a, bc)
        assert(luaP:getOpMode(o) == luaP.OpMode.iABx or luaP:getOpMode(o) == luaP.OpMode.iAsBx)
        assert(luaP:getCMode(o) == luaP.OpArgMask.OpArgN)

        return self:code(fs, luaP:CREATE_ABx(o, a, bc), fs.ls.lastline)
    end
    function luaK:setlist(fs, base, nelems, tostore)
        local c = math.floor((nelems - 1) / luaP.LFIELDS_PER_FLUSH) + 1
        local b = (tostore == luaY.LUA_MULTRET) and 0 or tostore

        assert(tostore ~= 0)

        if c <= luaP.MAXARG_C then
            self:codeABC(fs, 'OP_SETLIST', base, b, c)
        else
            self:codeABC(fs, 'OP_SETLIST', base, b, 0)
            self:code(fs, luaP:CREATE_Inst(c), fs.ls.lastline)
        end

        fs.freereg = base + 1
    end

    return function(a)
        luaY = a

        return luaK
    end
end
defs['VM/LuaP'] = function(script, require)
    local luaP = {}

    luaP.OpMode = {
        iABC = 0,
        iABx = 1,
        iAsBx = 2,
    }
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
    luaP.MAXARG_Bx = math.ldexp(1, luaP.SIZE_Bx) - 1
    luaP.MAXARG_sBx = math.floor(luaP.MAXARG_Bx / 2)
    luaP.MAXARG_A = math.ldexp(1, luaP.SIZE_A) - 1
    luaP.MAXARG_B = math.ldexp(1, luaP.SIZE_B) - 1
    luaP.MAXARG_C = math.ldexp(1, luaP.SIZE_C) - 1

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
        return {
            OP = self.OpCode[o],
            A = a,
            B = b,
            C = c,
        }
    end
    function luaP:CREATE_ABx(o, a, bc)
        return {
            OP = self.OpCode[o],
            A = a,
            Bx = bc,
        }
    end
    function luaP:CREATE_Inst(c)
        local o = c % 64

        c = (c - o) / 64

        local a = c % 256

        c = (c - a) / 256

        return self:CREATE_ABx(o, a, c)
    end
    function luaP:Instruction(i)
        if i.Bx then
            i.C = i.Bx % 512
            i.B = (i.Bx - i.C) / 512
        end

        local I = i.A * 64 + i.OP
        local c0 = I % 256

        I = i.C * 64 + (I - c0) / 256

        local c1 = I % 256

        I = i.B * 128 + (I - c1) / 256

        local c2 = I % 256
        local c3 = (I - c2) / 256

        return string.char(c0, c1, c2, c3)
    end
    function luaP:DecodeInst(x)
        local byte = string.byte
        local i = {}
        local I = byte(x, 1)
        local op = I % 64

        i.OP = op
        I = byte(x, 2) * 4 + (I - op) / 64

        local a = I % 256

        i.A = a
        I = byte(x, 3) * 4 + (I - a) / 256

        local c = I % 512

        i.C = c
        i.B = byte(x, 4) * 2 + (I - c) / 512

        local opmode = self.OpMode[tonumber(string.sub(self.opmodes[op + 1], 7, 7))]

        if opmode ~= 'iABC' then
            i.Bx = i.B * 512 + i.C
        end

        return i
    end

    luaP.BITRK = math.ldexp(1, luaP.SIZE_B - 1)

    function luaP:ISK(x)
        return x >= self.BITRK
    end
    function luaP:INDEXK(x)
        return x - self.BITRK
    end

    luaP.MAXINDEXRK = luaP.BITRK - 1

    function luaP:RKASK(x)
        return x + self.BITRK
    end

    luaP.NO_REG = luaP.MAXARG_A
    luaP.opnames = {}
    luaP.OpCode = {}
    luaP.ROpCode = {}

    local i = 0

    for v in string.gmatch(
[[MOVE LOADK LOADBOOL LOADNIL GETUPVAL
GETGLOBAL GETTABLE SETGLOBAL SETUPVAL SETTABLE
NEWTABLE SELF ADD SUB MUL
DIV MOD POW UNM NOT
LEN CONCAT JMP EQ LT
LE TEST TESTSET CALL TAILCALL
RETURN FORLOOP FORPREP TFORLOOP SETLIST
CLOSE CLOSURE VARARG
]], '%S+')do
        local n = 'OP_' .. v

        luaP.opnames[i] = v
        luaP.OpCode[n] = i
        luaP.ROpCode[i] = n
        i = i + 1
    end

    luaP.NUM_OPCODES = i
    luaP.OpArgMask = {
        OpArgN = 0,
        OpArgU = 1,
        OpArgR = 2,
        OpArgK = 3,
    }

    function luaP:getOpMode(m)
        return self.opmodes[self.OpCode[m] ] % 4
    end
    function luaP:getBMode(m)
        return math.floor(self.opmodes[self.OpCode[m] ] / 16) % 4
    end
    function luaP:getCMode(m)
        return math.floor(self.opmodes[self.OpCode[m] ] / 4) % 4
    end
    function luaP:testAMode(m)
        return math.floor(self.opmodes[self.OpCode[m] ] / 64) % 2
    end
    function luaP:testTMode(m)
        return math.floor(self.opmodes[self.OpCode[m] ] / 128)
    end

    luaP.LFIELDS_PER_FLUSH = 50

    local function opmode(t, a, b, c, m)
        local luaP = luaP

        return t * 128 + a * 64 + luaP.OpArgMask[b] * 16 + luaP.OpArgMask[c] * 4 + luaP.OpMode[m]
    end

    luaP.opmodes = {
        opmode(0, 1, 'OpArgK', 'OpArgN', 'iABx'),
        opmode(0, 1, 'OpArgU', 'OpArgU', 'iABC'),
        opmode(0, 1, 'OpArgR', 'OpArgN', 'iABC'),
        opmode(0, 1, 'OpArgU', 'OpArgN', 'iABC'),
        opmode(0, 1, 'OpArgK', 'OpArgN', 'iABx'),
        opmode(0, 1, 'OpArgR', 'OpArgK', 'iABC'),
        opmode(0, 0, 'OpArgK', 'OpArgN', 'iABx'),
        opmode(0, 0, 'OpArgU', 'OpArgN', 'iABC'),
        opmode(0, 0, 'OpArgK', 'OpArgK', 'iABC'),
        opmode(0, 1, 'OpArgU', 'OpArgU', 'iABC'),
        opmode(0, 1, 'OpArgR', 'OpArgK', 'iABC'),
        opmode(0, 1, 'OpArgK', 'OpArgK', 'iABC'),
        opmode(0, 1, 'OpArgK', 'OpArgK', 'iABC'),
        opmode(0, 1, 'OpArgK', 'OpArgK', 'iABC'),
        opmode(0, 1, 'OpArgK', 'OpArgK', 'iABC'),
        opmode(0, 1, 'OpArgK', 'OpArgK', 'iABC'),
        opmode(0, 1, 'OpArgK', 'OpArgK', 'iABC'),
        opmode(0, 1, 'OpArgR', 'OpArgN', 'iABC'),
        opmode(0, 1, 'OpArgR', 'OpArgN', 'iABC'),
        opmode(0, 1, 'OpArgR', 'OpArgN', 'iABC'),
        opmode(0, 1, 'OpArgR', 'OpArgR', 'iABC'),
        opmode(0, 0, 'OpArgR', 'OpArgN', 'iAsBx'),
        opmode(1, 0, 'OpArgK', 'OpArgK', 'iABC'),
        opmode(1, 0, 'OpArgK', 'OpArgK', 'iABC'),
        opmode(1, 0, 'OpArgK', 'OpArgK', 'iABC'),
        opmode(1, 1, 'OpArgR', 'OpArgU', 'iABC'),
        opmode(1, 1, 'OpArgR', 'OpArgU', 'iABC'),
        opmode(0, 1, 'OpArgU', 'OpArgU', 'iABC'),
        opmode(0, 1, 'OpArgU', 'OpArgU', 'iABC'),
        opmode(0, 0, 'OpArgU', 'OpArgN', 'iABC'),
        opmode(0, 1, 'OpArgR', 'OpArgN', 'iAsBx'),
        opmode(0, 1, 'OpArgR', 'OpArgN', 'iAsBx'),
        opmode(1, 0, 'OpArgN', 'OpArgU', 'iABC'),
        opmode(0, 0, 'OpArgU', 'OpArgU', 'iABC'),
        opmode(0, 0, 'OpArgN', 'OpArgN', 'iABC'),
        opmode(0, 1, 'OpArgU', 'OpArgN', 'iABx'),
        opmode(0, 1, 'OpArgU', 'OpArgN', 'iABC'),
    }
    luaP.opmodes[0] = opmode(0, 1, 'OpArgR', 'OpArgN', 'iABC')

    return luaP
end
defs['VM/LuaU'] = function(script, require)
    local luaU = {}
    local luaP = require(script and script.Parent.LuaP or 'LuaP')

    luaU.LUA_SIGNATURE = '\27Lua'
    luaU.LUA_TNUMBER = 3
    luaU.LUA_TSTRING = 4
    luaU.LUA_TNIL = 0
    luaU.LUA_TBOOLEAN = 1
    luaU.LUA_TNONE = -1
    luaU.LUAC_VERSION = 0x51
    luaU.LUAC_FORMAT = 0
    luaU.LUAC_HEADERSIZE = 12

    function luaU:make_setS()
        local buff = {}

        buff.data = ''

        local writer = function(s, buff)
            if not s then
                return 0
            end

            buff.data = buff.data .. s

            return 0
        end

        return writer, buff
    end
    function luaU:make_setF(filename)
        local buff = {}

        buff.h = type(filename) == 'string' and io.open(filename, 'wb') or filename

        if not buff.h then
            return nil
        end

        local writer = function(s, buff)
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
    function luaU:ttype(o)
        local tt = type(o.value)

        if tt == 'number' then
            return self.LUA_TNUMBER
        elseif tt == 'string' then
            return self.LUA_TSTRING
        elseif tt == 'nil' then
            return self.LUA_TNIL
        elseif tt == 'boolean' then
            return self.LUA_TBOOLEAN
        else
            return self.LUA_TNONE
        end
    end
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

        if x == 0 then
            mantissa, exponent = 0, 0
        elseif x == 1 / 0 then
            mantissa, exponent = 0, 2047
        else
            mantissa = (mantissa * 2 - 1) * math.ldexp(0.5, 53)
            exponent = exponent + 1022
        end

        local v, byte = ''

        x = math.floor(mantissa)

        for i = 1, 6 do
            x, byte = grab_byte(x)
            v = v .. byte
        end

        x, byte = grab_byte(exponent * 16 + x)
        v = v .. byte
        x, byte = grab_byte(sign * 128 + x)
        v = v .. byte

        return v
    end
    function luaU:from_int(x)
        local v = ''

        x = math.floor(x)

        if x < 0 then
            x = 4294967296 + x
        end

        for i = 1, 4 do
            local c = x % 256

            v = v .. string.char(c)
            x = math.floor(x / 256)
        end

        return v
    end
    function luaU:DumpBlock(b, D)
        if D.status == 0 then
            D.status = D.write(b, D.data)
        end
    end
    function luaU:DumpChar(y, D)
        self:DumpBlock(string.char(y), D)
    end
    function luaU:DumpInt(x, D)
        self:DumpBlock(self:from_int(x), D)
    end
    function luaU:DumpNumber(x, D)
        self:DumpBlock(self:from_double(x), D)
    end
    function luaU:DumpString(s, D)
        if s == nil then
            self:DumpInt(0, D)
        else
            s = s .. '\0'

            self:DumpInt(#s, D)
            self:DumpBlock(s, D)
        end
    end
    function luaU:DumpCode(f, D)
        local n = f.sizecode

        self:DumpInt(n, D)

        for i = 0, n - 1 do
            self:DumpBlock(luaP:Instruction(f.code[i]), D)
        end
    end
    function luaU:DumpConstants(f, D)
        local n = f.sizek

        self:DumpInt(n, D)

        for i = 0, n - 1 do
            local o = f.k[i]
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
            end
        end

        n = f.sizep

        self:DumpInt(n, D)

        for i = 0, n - 1 do
            self:DumpFunction(f.p[i], f.source, D)
        end
    end
    function luaU:DumpDebug(f, D)
        local n

        n = D.strip and 0 or f.sizelineinfo

        self:DumpInt(n, D)

        for i = 0, n - 1 do
            self:DumpInt(f.lineinfo[i], D)
        end

        n = D.strip and 0 or f.sizelocvars

        self:DumpInt(n, D)

        for i = 0, n - 1 do
            self:DumpString(f.locvars[i].varname, D)
            self:DumpInt(f.locvars[i].startpc, D)
            self:DumpInt(f.locvars[i].endpc, D)
        end

        n = D.strip and 0 or f.sizeupvalues

        self:DumpInt(n, D)

        for i = 0, n - 1 do
            self:DumpString(f.upvalues[i], D)
        end
    end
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
    function luaU:DumpHeader(D)
        local h = self:header()

        assert(#h == self.LUAC_HEADERSIZE)
        self:DumpBlock(h, D)
    end
    function luaU:header()
        local x = 1

        return self.LUA_SIGNATURE .. string.char(self.LUAC_VERSION, self.LUAC_FORMAT, x, 4, 4, 4, 8, 0)
    end
    function luaU:dump(L, f, w, data, strip)
        local D = {}

        D.L = L
        D.write = w
        D.data = data
        D.strip = strip
        D.status = 0

        self:DumpHeader(D)
        self:DumpFunction(f, nil, D)
        D.write(nil, D.data)

        return D.status
    end

    return luaU
end
defs['VM/LuaX'] = function(script, require)
    local luaZ = require(script and script.Parent.LuaZ or 'LuaZ')
    local luaX = {}

    luaX.RESERVED = 
[[TK_AND and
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
    luaX.MAXSRC = 80
    luaX.MAX_INT = 2147483645
    luaX.LUA_QS = "'%s'"
    luaX.LUA_COMPAT_LSTR = 1
    luaX.DEOP = {
        ['getf' .. 'env'] = true,
        ['setf' .. 'env'] = true,
        ['_' .. 'ENV'] = true,
    }
    luaX.GLOBALVARS = 
[[_G _VERSION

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

    function luaX:init()
        local tokens, enums, globalvars = {}, {}, {}

        for v in string.gmatch(self.RESERVED, '[^\n]+')do
            local _, _, tok, str = string.find(v, '(%S+)%s+(%S+)')

            tokens[tok] = str
            enums[str] = tok
        end
        for v in string.gmatch(self.GLOBALVARS, '[^%s]+')do
            globalvars[v] = true
        end

        self.tokens = tokens
        self.enums = enums
        self.globalvars = globalvars
    end
    function luaX:chunkid(source, bufflen)
        local out
        local first = string.sub(source, 1, 1)

        if first == '=' then
            out = string.sub(source, 2, bufflen)
        else
            if first == '@' then
                source = string.sub(source, 2)
                bufflen = bufflen - #" '...' "

                local l = #source

                out = ''

                if l > bufflen then
                    source = string.sub(source, 1 + l - bufflen)
                    out = out .. '...'
                end

                out = out .. source
            else
                local len = string.find(source, '[\n\r]')

                len = len and (len - 1) or #source
                bufflen = bufflen - #' [string "..."] '

                if len > bufflen then
                    len = bufflen
                end

                out = '[string "'

                if len < #source then
                    out = out .. string.sub(source, 1, len) .. '...'
                else
                    out = out .. source
                end

                out = out .. '"]'
            end
        end

        return out
    end
    function luaX:token2str(ls, token)
        if string.sub(token, 1, 3) ~= 'TK_' then
            if string.find(token, '%c') then
                return string.format('char(%d)', string.byte(token))
            end

            return token
        else
        end

        return self.tokens[token]
    end
    function luaX:lexerror(ls, msg, token)
        local function txtToken(ls, token)
            if token == 'TK_NAME' or token == 'TK_STRING' or token == 'TK_NUMBER' then
                return ls.buff
            else
                return self:token2str(ls, token)
            end
        end

        local buff = self:chunkid(ls.source, self.MAXSRC)
        local msg = string.format('%s:%d: %s', buff, ls.linenumber, msg)

        if token then
            msg = string.format('%s near ' .. self.LUA_QS, msg, txtToken(ls, token))
        end

        error(msg)
    end
    function luaX:syntaxerror(ls, msg)
        self:lexerror(ls, msg, ls.t.token)
    end
    function luaX:currIsNewline(ls)
        return ls.current == '\n' or ls.current == '\r'
    end
    function luaX:inclinenumber(ls)
        local old = ls.current

        self:nextc(ls)

        if self:currIsNewline(ls) and ls.current ~= old then
            self:nextc(ls)
        end

        ls.linenumber = ls.linenumber + 1

        if ls.linenumber >= self.MAX_INT then
            self:syntaxerror(ls, 'chunk has too many lines')
        end
    end
    function luaX:setinput(L, ls, z, source)
        if not ls then
            ls = {}
        end
        if not ls.lookahead then
            ls.lookahead = {}
        end
        if not ls.t then
            ls.t = {}
        end

        ls.decpoint = '.'
        ls.L = L
        ls.lookahead.token = 'TK_EOS'
        ls.z = z
        ls.fs = nil
        ls.linenumber = 1
        ls.lastline = 1
        ls.source = source
        ls.safeenv = true
        ls.usedglobals = {}

        self:nextc(ls)
    end
    function luaX:check_next(ls, set)
        if not string.find(set, ls.current, 1, 1) then
            return false
        end

        self:save_and_next(ls)

        return true
    end
    function luaX:next(ls)
        ls.lastline = ls.linenumber

        if ls.lookahead.token ~= 'TK_EOS' then
            ls.t.seminfo = ls.lookahead.seminfo
            ls.t.token = ls.lookahead.token
            ls.lookahead.token = 'TK_EOS'
        else
            ls.t.token, ls.t.seminfo, ls.linenumber = self:poptk(ls)
        end
    end
    function luaX:lookahead(ls)
        ls.lookahead.token, ls.lookahead.seminfo, ls.lookahead.linenumber = self:poptk(ls)
    end
    function luaX:nextc(ls)
        local c = luaZ:zgetc(ls.z)

        ls.current = c

        return c
    end
    function luaX:save(ls, c)
        local buff = ls.buff

        ls.buff = buff .. c
    end
    function luaX:save_and_next(ls)
        self:save(ls, ls.current)

        return self:nextc(ls)
    end
    function luaX:str2d(s)
        if string.match(string.lower(s), '[^b%da-f_]_') or string.match(string.lower(s), '_[^%da-f_]') then
            return nil
        end

        s = string.gsub(s, '_', '')

        local result = tonumber(s)

        if result then
            return result
        end
        if string.lower(string.sub(s, 1, 2)) == '0x' then
            result = tonumber(s, 16)

            if result then
                return result
            end
        elseif string.lower(string.sub(s, 1, 2)) == '0b' then
            if string.match(string.sub(s, 3), '[^01]') then
                return nil
            end

            local bin = string.reverse(string.sub(s, 3))
            local sum = 0

            for i = 1, string.len(bin)do
                sum = sum + bit32.lshift(string.sub(bin, i, i) == '1' and 1 or 0, i - 1)
            end

            return sum
        end

        return nil
    end
    function luaX:buffreplace(ls, from, to)
        local result, buff = '', ls.buff

        for p = 1, #buff do
            local c = string.sub(buff, p, p)

            if c == from then
                c = to
            end

            result = result .. c
        end

        ls.buff = result
    end
    function luaX:trydecpoint(ls, Token)
        local old = ls.decpoint

        self:buffreplace(ls, old, ls.decpoint)

        local seminfo = self:str2d(ls.buff)

        Token.seminfo = seminfo

        if not seminfo then
            self:buffreplace(ls, ls.decpoint, '.')
            self:lexerror(ls, 'malformed number', 'TK_NUMBER')
        end
    end
    function luaX:read_numeral(ls, Token)
        repeat
            self:save_and_next(ls)
        until string.find(ls.current, '%D') and ls.current ~= '.'

        if self:check_next(ls, 'Ee') then
            self:check_next(ls, '+-')
        end

        while string.find(ls.current, '^%w$') or ls.current == '_' do
            self:save_and_next(ls)
        end

        self:buffreplace(ls, '.', ls.decpoint)

        local seminfo = self:str2d(ls.buff)

        Token.seminfo = seminfo

        if not seminfo then
            self:trydecpoint(ls, Token)
        end
    end
    function luaX:skip_sep(ls)
        local count = 0
        local s = ls.current

        self:save_and_next(ls)

        while ls.current == '=' do
            self:save_and_next(ls)

            count = count + 1
        end

        return (ls.current == s) and count or -count - 1
    end
    function luaX:read_long_string(ls, Token, sep)
        local cont = 0

        self:save_and_next(ls)

        if self:currIsNewline(ls) then
            self:inclinenumber(ls)
        end

        while true do
            local c = ls.current

            if c == 'EOZ' then
                self:lexerror(ls, Token and 'unfinished long string' or 'unfinished long comment', 'TK_EOS')
            elseif c == '[' then
                if self.LUA_COMPAT_LSTR then
                    if self:skip_sep(ls) == sep then
                        self:save_and_next(ls)

                        cont = cont + 1

                        if self.LUA_COMPAT_LSTR == 1 then
                            if sep == 0 then
                                self:lexerror(ls, 'nesting of [[...]] is deprecated', '[')
                            end
                        end
                    end
                end
            elseif c == ']' then
                if self:skip_sep(ls) == sep then
                    self:save_and_next(ls)

                    if self.LUA_COMPAT_LSTR and self.LUA_COMPAT_LSTR == 2 then
                        cont = cont - 1

                        if sep == 0 and cont >= 0 then
                            break
                        end
                    end

                    break
                end
            elseif self:currIsNewline(ls) then
                self:save(ls, '\n')
                self:inclinenumber(ls)

                if not Token then
                    ls.buff = ''
                end
            else
                if Token then
                    self:save_and_next(ls)
                else
                    self:nextc(ls)
                end
            end
        end

        if Token then
            local p = 3 + sep

            Token.seminfo = string.sub(ls.buff, p, -p)
        end
    end
    function luaX:read_string(ls, del, Token)
        self:save_and_next(ls)

        while ls.current ~= del do
            local c = ls.current

            if c == 'EOZ' then
                self:lexerror(ls, 'unfinished string', 'TK_EOS')
            elseif self:currIsNewline(ls) then
                self:lexerror(ls, 'unfinished string', 'TK_STRING')
            elseif c == '\\' then
                c = self:nextc(ls)

                if self:currIsNewline(ls) then
                    self:save(ls, '\n')
                    self:inclinenumber(ls)
                elseif c ~= 'EOZ' then
                    local i = string.find('abfnrtv', c, 1, 1)

                    if i then
                        self:save(ls, string.sub('\a\b\f\n\r\t\v', i, i))
                        self:nextc(ls)
                    elseif c == 'u' then
                        assert(utf8 and utf8.char, 'No utf8 library found! Cannot decode UTF8 string literal!')

                        if self:nextc(ls) ~= '{' then
                            self:lexerror('Sounds like a skill issue', 'TK_STRING')
                        end

                        local unicodeCharacter = ''

                        while true do
                            c = self:nextc(ls)

                            if c == '}' then
                                break
                            elseif string.match(c, '%x') then
                                unicodeCharacter = unicodeCharacter .. c
                            else
                                self:lexerror(string.format(
[[Invalid unicode character sequence. Expected alphanumeric character, got %s. Did you forget to close the code sequence with a curly bracket?]], c), 'TK_STRING')
                            end
                        end

                        if not tonumber(unicodeCharacter, 16) or not utf8.char(tonumber(unicodeCharacter, 16)) then
                            self:lexerror(string.format('Invalid UTF8 char %s. Expected a valid UTF8 character code', unicodeCharacter), 'TK_STRING')
                        else
                            self:save(ls, utf8.char(tonumber(unicodeCharacter)))
                        end
                    elseif string.lower(c) == 'x' then
                        local hexNum = self:nextc(ls) .. self:nextc(ls)

                        if not string.match(string.upper(hexNum), '%x') then
                            self:lexerror(string.format(
[[Invalid hex string literal. Expected valid string literal, got %s]], hexNum), 'TK_STRING')
                        else
                            self:save(ls, string.char(tonumber(hexNum, 16)))
                        end
                    elseif string.lower(c) == 'z' then
                        local c = luaX:nextc(ls)

                        if c == del then
                            break
                        else
                            self:save(ls, c)
                        end
                    elseif not string.find(c, '%d') then
                        self:save_and_next(ls)
                    else
                        c, i = 0, 0

                        repeat
                            c = 10 * c + ls.current

                            self:nextc(ls)

                            i = i + 1
                        until i >= 3 or not string.find(ls.current, '%d')

                        if c > 255 then
                            self:lexerror(ls, 'escape sequence too large', 'TK_STRING')
                        end

                        self:save(ls, string.char(c))
                    end
                end
            else
                self:save_and_next(ls)
            end
        end

        self:save_and_next(ls)

        Token.seminfo = string.sub(ls.buff, 2, -2)
    end
    function luaX:poptk(ls)
        if ls.lexercache then
            local tkdata = ls.lexercache
            local data = tkdata[tkdata.n]

            tkdata.n, tkdata[tkdata.n] = tkdata.n - 1, nil

            return data.type or 'TK_EOS', data.seminfo or '', data.line
        end

        local tkdata = {}

        ls.lexercache = tkdata

        while true do
            local type = luaX:llex(ls, ls.t)

            table.insert(tkdata, {
                type = type,
                seminfo = ls.t.seminfo,
                line = ls.linenumber,
            })

            if type == 'TK_EOS' then
                break
            end
        end

        local len = #tkdata

        tkdata.n = len
        ls.linenumber, ls.lastline, ls.lookahead.token = 1, 1, 'TK_EOS'

        for i = 1, math.floor(len / 2)do
            local j = len - i + 1

            tkdata[i], tkdata[j] = tkdata[j], tkdata[i]
        end

        local usedglobals = ls.usedglobals

        if ls.safeenv and #usedglobals > 0 then
            for i = #usedglobals, 1, -1 do
                tkdata.n = tkdata.n + 2
                tkdata[tkdata.n - 1], tkdata[tkdata.n] = {
                    type = 'TK_NAME',
                    seminfo = usedglobals[i],
                    line = 1,
                }, {
                    type = ',',
                    seminfo = ',',
                    line = 1,
                }
            end

            tkdata[tkdata.n] = {
                type = '=',
                seminfo = '=',
                line = 1,
            }

            for i = #usedglobals, 1, -1 do
                tkdata.n = tkdata.n + 2
                tkdata[tkdata.n - 1], tkdata[tkdata.n] = {
                    type = 'TK_NAME',
                    seminfo = usedglobals[i],
                    line = 1,
                }, {
                    type = ',',
                    seminfo = ',',
                    line = 1,
                }
            end

            tkdata[tkdata.n] = {
                type = 'TK_LOCAL',
                seminfo = 'local',
                line = 1,
            }
        end

        return self:poptk(ls)
    end
    function luaX:llex(ls, Token)
        ls.buff = ''

        while true do
            local c = ls.current

            if self:currIsNewline(ls) then
                self:inclinenumber(ls)
            elseif c == '-' then
                c = self:nextc(ls)

                if c == '=' then
                    self:nextc(ls)

                    return 'TK_ASSIGN_SUB'
                elseif c ~= '-' then
                    return '-'
                end

                local sep = -1

                if self:nextc(ls) == '[' then
                    sep = self:skip_sep(ls)
                    ls.buff = ''
                end
                if sep >= 0 then
                    self:read_long_string(ls, nil, sep)

                    ls.buff = ''
                else
                    while not self:currIsNewline(ls) and ls.current ~= 'EOZ' do
                        self:nextc(ls)
                    end
                end
            elseif c == '[' then
                local sep = self:skip_sep(ls)

                if sep >= 0 then
                    self:read_long_string(ls, Token, sep)

                    return 'TK_STRING'
                elseif sep == -1 then
                    return '['
                else
                    self:lexerror(ls, 'invalid long string delimiter', 'TK_STRING')
                end
            elseif c == '+' then
                c = self:nextc(ls)

                if c ~= '=' then
                    return '+'
                else
                    self:nextc(ls)

                    return 'TK_ASSIGN_ADD'
                end
            elseif c == '*' then
                c = self:nextc(ls)

                if c ~= '=' then
                    return '*'
                else
                    self:nextc(ls)

                    return 'TK_ASSIGN_MUL'
                end
            elseif c == '/' then
                c = self:nextc(ls)

                if c ~= '=' then
                    return '/'
                else
                    self:nextc(ls)

                    return 'TK_ASSIGN_DIV'
                end
            elseif c == '%' then
                c = self:nextc(ls)

                if c ~= '=' then
                    return '%'
                else
                    self:nextc(ls)

                    return 'TK_ASSIGN_MOD'
                end
            elseif c == '^' then
                c = self:nextc(ls)

                if c ~= '=' then
                    return '^'
                else
                    self:nextc(ls)

                    return 'TK_ASSIGN_POW'
                end
            elseif c == '=' then
                c = self:nextc(ls)

                if c ~= '=' then
                    return '='
                else
                    self:nextc(ls)

                    return 'TK_EQ'
                end
            elseif c == '<' then
                c = self:nextc(ls)

                if c ~= '=' then
                    return '<'
                else
                    self:nextc(ls)

                    return 'TK_LE'
                end
            elseif c == '>' then
                c = self:nextc(ls)

                if c ~= '=' then
                    return '>'
                else
                    self:nextc(ls)

                    return 'TK_GE'
                end
            elseif c == '~' then
                c = self:nextc(ls)

                if c ~= '=' then
                    return '~'
                else
                    self:nextc(ls)

                    return 'TK_NE'
                end
            elseif c == '"' or c == "'" then
                self:read_string(ls, c, Token)

                return 'TK_STRING'
            elseif c == '.' then
                c = self:save_and_next(ls)

                if self:check_next(ls, '.') then
                    if self:check_next(ls, '.') then
                        return 'TK_DOTS'
                    else
                        return 'TK_CONCAT'
                    end
                elseif not string.find(c, '%d') then
                    return '.'
                else
                    self:read_numeral(ls, Token)

                    return 'TK_NUMBER'
                end
            elseif c == 'EOZ' then
                return 'TK_EOS'
            else
                if string.find(c, '%s') then
                    self:nextc(ls)
                elseif string.find(c, '%d') then
                    self:read_numeral(ls, Token)

                    return 'TK_NUMBER'
                elseif string.find(c, '[_%a]') then
                    repeat
                        c = self:save_and_next(ls)
                    until c == 'EOZ' or not string.find(c, '[_%w]')

                    local ts = ls.buff
                    local tok = self.enums[ts]

                    if tok then
                        return tok
                    end
                    if self.DEOP[ts] then
                        ls.safeenv = false
                    elseif self.globalvars[ts] and not table.find(ls.usedglobals, ts) then
                        table.insert(ls.usedglobals, ts)
                    end

                    Token.seminfo = ts

                    return 'TK_NAME'
                else
                    self:nextc(ls)

                    return c
                end
            end
        end
    end

    return luaX
end
defs['VM/LuaY'] = function(script, require)
    local luaY = {}
    local luaX = require(script and script.Parent.LuaX or 'LuaX')
    local luaK = require(script and script.Parent.LuaK or 'LuaK')(luaY)
    local luaP = require(script and script.Parent.LuaP or 'LuaP')

    luaY.LUA_QS = luaX.LUA_QS or "'%s'"
    luaY.SHRT_MAX = 32767
    luaY.LUAI_MAXVARS = 200
    luaY.LUAI_MAXUPVALUES = 60
    luaY.MAX_INT = luaX.MAX_INT or 2147483645
    luaY.LUAI_MAXCCALLS = 200
    luaY.VARARG_HASARG = 1
    luaY.HASARG_MASK = 2
    luaY.VARARG_ISVARARG = 2
    luaY.VARARG_NEEDSARG = 4
    luaY.LUA_MULTRET = -1

    function luaY:LUA_QL(x)
        return "'" .. x .. "'"
    end
    function luaY:growvector(L, v, nelems, size, t, limit, e)
        if nelems >= limit then
            error(e)
        end
    end
    function luaY:newproto(L)
        local f = {}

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
    function luaY:int2fb(x)
        local e = 0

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
    function luaY:hasmultret(k)
        return k == 'VCALL' or k == 'VVARARG'
    end
    function luaY:getlocvar(fs, i)
        return fs.f.locvars[fs.actvar[i] ]
    end
    function luaY:checklimit(fs, v, l, m)
        if v > l then
            self:errorlimit(fs, l, m)
        end
    end
    function luaY:anchor_token(ls)
        if ls.t.token == 'TK_NAME' or ls.t.token == 'TK_STRING' then
        end
    end
    function luaY:error_expected(ls, token)
        luaX:syntaxerror(ls, string.format(self.LUA_QS .. ' expected', luaX:token2str(ls, token)))
    end
    function luaY:errorlimit(fs, limit, what)
        local msg = (fs.f.lineDefined == 0) and string.format('main function has more than %d %s', limit, what) or string.format('function at line %d has more than %d %s', fs.f.lineDefined, limit, what)

        luaX:lexerror(fs.ls, msg, 0)
    end
    function luaY:testnext(ls, c)
        if ls.t.token == c then
            luaX:next(ls)

            return true
        else
            return false
        end
    end
    function luaY:check(ls, c)
        if ls.t.token ~= c then
            self:error_expected(ls, c)
        end
    end
    function luaY:checknext(ls, c)
        self:check(ls, c)
        luaX:next(ls)
    end
    function luaY:check_condition(ls, c, msg)
        if not c then
            luaX:syntaxerror(ls, msg)
        end
    end
    function luaY:check_match(ls, what, who, where)
        if not self:testnext(ls, what) then
            if where == ls.linenumber then
                self:error_expected(ls, what)
            else
                luaX:syntaxerror(ls, string.format(self.LUA_QS .. ' expected (to close ' .. self.LUA_QS .. ' at line %d)', luaX:token2str(ls, what), luaX:token2str(ls, who), where))
            end
        end
    end
    function luaY:str_checkname(ls)
        self:check(ls, 'TK_NAME')

        local ts = ls.t.seminfo

        luaX:next(ls)

        return ts
    end
    function luaY:init_exp(e, k, i)
        e.f, e.t = luaK.NO_JUMP, luaK.NO_JUMP
        e.k = k
        e.info = i
    end
    function luaY:codestring(ls, e, s)
        self:init_exp(e, 'VK', luaK:stringK(ls.fs, s))
    end
    function luaY:checkname(ls, e)
        self:codestring(ls, e, self:str_checkname(ls))
    end
    function luaY:registerlocalvar(ls, varname)
        local fs = ls.fs
        local f = fs.f

        self:growvector(ls.L, f.locvars, fs.nlocvars, f.sizelocvars, nil, self.SHRT_MAX, 'too many local variables')

        f.locvars[fs.nlocvars] = {}
        f.locvars[fs.nlocvars].varname = varname

        local nlocvars = fs.nlocvars

        fs.nlocvars = fs.nlocvars + 1

        return nlocvars
    end
    function luaY:new_localvarliteral(ls, v, n)
        self:new_localvar(ls, v, n)
    end
    function luaY:new_localvar(ls, name, n)
        local fs = ls.fs

        self:checklimit(fs, fs.nactvar + n + 1, self.LUAI_MAXVARS, 'local variables')

        fs.actvar[fs.nactvar + n] = self:registerlocalvar(ls, name)
    end
    function luaY:adjustlocalvars(ls, nvars)
        local fs = ls.fs

        fs.nactvar = fs.nactvar + nvars

        for i = nvars, 1, -1 do
            self:getlocvar(fs, fs.nactvar - i).startpc = fs.pc
        end
    end
    function luaY:removevars(ls, tolevel)
        local fs = ls.fs

        while fs.nactvar > tolevel do
            fs.nactvar = fs.nactvar - 1
            self:getlocvar(fs, fs.nactvar).endpc = fs.pc
        end
    end
    function luaY:indexupvalue(fs, name, v)
        local f = fs.f

        for i = 0, f.nups - 1 do
            if fs.upvalues[i].k == v.k and fs.upvalues[i].info == v.info then
                assert(f.upvalues[i] == name)

                return i
            end
        end

        self:checklimit(fs, f.nups + 1, self.LUAI_MAXUPVALUES, 'upvalues')
        self:growvector(fs.L, f.upvalues, f.nups, f.sizeupvalues, nil, self.MAX_INT, '')

        f.upvalues[f.nups] = name

        assert(v.k == 'VLOCAL' or v.k == 'VUPVAL')

        fs.upvalues[f.nups] = {
            k = v.k,
            info = v.info,
        }

        local nups = f.nups

        f.nups = f.nups + 1

        return nups
    end
    function luaY:searchvar(fs, n)
        for i = fs.nactvar - 1, 0, -1 do
            if n == self:getlocvar(fs, i).varname then
                return i
            end
        end

        return -1
    end
    function luaY:markupval(fs, level)
        local bl = fs.bl

        while bl and bl.nactvar > level do
            bl = bl.previous
        end

        if bl then
            bl.upval = true
        end
    end
    function luaY:singlevaraux(fs, n, var, base)
        if fs == nil then
            self:init_exp(var, 'VGLOBAL', luaP.NO_REG)

            return 'VGLOBAL'
        else
            local v = self:searchvar(fs, n)

            if v >= 0 then
                self:init_exp(var, 'VLOCAL', v)

                if base == 0 then
                    self:markupval(fs, v)
                end

                return 'VLOCAL'
            else
                if self:singlevaraux(fs.prev, n, var, 0) == 'VGLOBAL' then
                    return 'VGLOBAL'
                end

                var.info = self:indexupvalue(fs, n, var)
                var.k = 'VUPVAL'

                return 'VUPVAL'
            end
        end
    end
    function luaY:singlevar(ls, var)
        local varname = self:str_checkname(ls)
        local fs = ls.fs

        if self:singlevaraux(fs, varname, var, 1) == 'VGLOBAL' then
            var.info = luaK:stringK(fs, varname)
        end
    end
    function luaY:adjust_assign(ls, nvars, nexps, e)
        local fs = ls.fs
        local extra = nvars - nexps

        if self:hasmultret(e.k) then
            extra = extra + 1

            if extra <= 0 then
                extra = 0
            end

            luaK:setreturns(fs, e, extra)

            if extra > 1 then
                luaK:reserveregs(fs, extra - 1)
            end
        else
            if e.k ~= 'VVOID' then
                luaK:exp2nextreg(fs, e)
            end
            if extra > 0 then
                local reg = fs.freereg

                luaK:reserveregs(fs, extra)
                luaK:_nil(fs, reg, extra)
            end
        end
    end
    function luaY:enterlevel(ls)
        ls.L.nCcalls = ls.L.nCcalls + 1

        if ls.L.nCcalls > self.LUAI_MAXCCALLS then
            luaX:lexerror(ls, 'chunk has too many syntax levels', 0)
        end
    end
    function luaY:leavelevel(ls)
        ls.L.nCcalls = ls.L.nCcalls - 1
    end
    function luaY:enterblock(fs, bl, isbreakable)
        bl.breaklist = luaK.NO_JUMP
        bl.isbreakable = isbreakable
        bl.nactvar = fs.nactvar
        bl.upval = false
        bl.previous = fs.bl
        fs.bl = bl

        assert(fs.freereg == fs.nactvar)
    end
    function luaY:leaveblock(fs)
        local bl = fs.bl

        fs.bl = bl.previous

        self:removevars(fs.ls, bl.nactvar)

        if bl.upval then
            luaK:codeABC(fs, 'OP_CLOSE', bl.nactvar, 0, 0)
        end

        assert(not bl.isbreakable or not bl.upval)
        assert(bl.nactvar == fs.nactvar)

        fs.freereg = fs.nactvar

        luaK:patchtohere(fs, bl.breaklist)
    end
    function luaY:pushclosure(ls, func, v)
        local fs = ls.fs
        local f = fs.f

        self:growvector(ls.L, f.p, fs.np, f.sizep, nil, luaP.MAXARG_Bx, 'constant table overflow')

        f.p[fs.np] = func.f
        fs.np = fs.np + 1

        self:init_exp(v, 'VRELOCABLE', luaK:codeABx(fs, 'OP_CLOSURE', 0, fs.np - 1))

        for i = 0, func.f.nups - 1 do
            local o = (func.upvalues[i].k == 'VLOCAL') and 'OP_MOVE' or 'OP_GETUPVAL'

            luaK:codeABC(fs, o, 0, func.upvalues[i].info, 0)
        end
    end
    function luaY:open_func(ls, fs)
        local L = ls.L
        local f = self:newproto(ls.L)

        fs.f = f
        fs.prev = ls.fs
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
        f.maxstacksize = 2
        fs.h = {}
    end
    function luaY:close_func(ls)
        local L = ls.L
        local fs = ls.fs
        local f = fs.f

        self:removevars(ls, 0)
        luaK:ret(fs, 0, 0)

        f.sizecode = fs.pc
        f.sizelineinfo = fs.pc
        f.sizek = fs.nk
        f.sizep = fs.np
        f.sizelocvars = fs.nlocvars
        f.sizeupvalues = f.nups

        assert(fs.bl == nil)

        ls.fs = fs.prev

        if fs then
            self:anchor_token(ls)
        end
    end
    function luaY:parser(L, z, buff, name)
        local lexstate = {}

        lexstate.t = {}
        lexstate.lookahead = {}

        local funcstate = {}

        funcstate.upvalues = {}
        funcstate.actvar = {}
        L.nCcalls = 0
        lexstate.buff = buff

        luaX:setinput(L, lexstate, z, name)
        self:open_func(lexstate, funcstate)

        funcstate.f.is_vararg = self.VARARG_ISVARARG

        luaX:next(lexstate)
        self:chunk(lexstate)
        self:check(lexstate, 'TK_EOS')
        self:close_func(lexstate)
        assert(funcstate.prev == nil)
        assert(funcstate.f.nups == 0)
        assert(lexstate.fs == nil)

        return funcstate.f
    end
    function luaY:field(ls, v)
        local fs = ls.fs
        local key = {}

        luaK:exp2anyreg(fs, v)
        luaX:next(ls)
        self:checkname(ls, key)
        luaK:indexed(fs, v, key)
    end
    function luaY:yindex(ls, v)
        luaX:next(ls)
        self:expr(ls, v)
        luaK:exp2val(ls.fs, v)
        self:checknext(ls, ']')
    end
    function luaY:recfield(ls, cc)
        local fs = ls.fs
        local reg = ls.fs.freereg
        local key, val = {}, {}

        if ls.t.token == 'TK_NAME' then
            self:checklimit(fs, cc.nh, self.MAX_INT, 'items in a constructor')
            self:checkname(ls, key)
        else
            self:yindex(ls, key)
        end

        cc.nh = cc.nh + 1

        self:checknext(ls, '=')

        local rkkey = luaK:exp2RK(fs, key)

        self:expr(ls, val)
        luaK:codeABC(fs, 'OP_SETTABLE', cc.t.info, rkkey, luaK:exp2RK(fs, val))

        fs.freereg = reg
    end
    function luaY:closelistfield(fs, cc)
        if cc.v.k == 'VVOID' then
            return
        end

        luaK:exp2nextreg(fs, cc.v)

        cc.v.k = 'VVOID'

        if cc.tostore == luaP.LFIELDS_PER_FLUSH then
            luaK:setlist(fs, cc.t.info, cc.na, cc.tostore)

            cc.tostore = 0
        end
    end
    function luaY:lastlistfield(fs, cc)
        if cc.tostore == 0 then
            return
        end
        if self:hasmultret(cc.v.k) then
            luaK:setmultret(fs, cc.v)
            luaK:setlist(fs, cc.t.info, cc.na, self.LUA_MULTRET)

            cc.na = cc.na - 1
        else
            if cc.v.k ~= 'VVOID' then
                luaK:exp2nextreg(fs, cc.v)
            end

            luaK:setlist(fs, cc.t.info, cc.na, cc.tostore)
        end
    end
    function luaY:listfield(ls, cc)
        self:expr(ls, cc.v)
        self:checklimit(ls.fs, cc.na, self.MAX_INT, 'items in a constructor')

        cc.na = cc.na + 1
        cc.tostore = cc.tostore + 1
    end
    function luaY:constructor(ls, t)
        local fs = ls.fs
        local line = ls.linenumber
        local pc = luaK:codeABC(fs, 'OP_NEWTABLE', 0, 0, 0)
        local cc = {}

        cc.v = {}
        cc.na, cc.nh, cc.tostore = 0, 0, 0
        cc.t = t

        self:init_exp(t, 'VRELOCABLE', pc)
        self:init_exp(cc.v, 'VVOID', 0)
        luaK:exp2nextreg(ls.fs, t)
        self:checknext(ls, '{')

        repeat
            assert(cc.v.k == 'VVOID' or cc.tostore > 0)

            if ls.t.token == '}' then
                break
            end

            self:closelistfield(fs, cc)

            local c = ls.t.token

            if c == 'TK_NAME' then
                luaX:lookahead(ls)

                if ls.lookahead.token ~= '=' then
                    self:listfield(ls, cc)
                else
                    self:recfield(ls, cc)
                end
            elseif c == '[' then
                self:recfield(ls, cc)
            else
                self:listfield(ls, cc)
            end
        until not self:testnext(ls, ',') and not self:testnext(ls, ';')

        self:check_match(ls, '}', '{', line)
        self:lastlistfield(fs, cc)
        luaP:SETARG_B(fs.f.code[pc], self:int2fb(cc.na))
        luaP:SETARG_C(fs.f.code[pc], self:int2fb(cc.nh))
    end
    function luaY:parlist(ls)
        local fs = ls.fs
        local f = fs.f
        local nparams = 0

        f.is_vararg = 0

        if ls.t.token ~= ')' then
            repeat
                local c = ls.t.token

                if c == 'TK_NAME' then
                    self:new_localvar(ls, self:str_checkname(ls), nparams)

                    nparams = nparams + 1
                elseif c == 'TK_DOTS' then
                    luaX:next(ls)
                    self:new_localvarliteral(ls, 'arg', nparams)

                    nparams = nparams + 1
                    f.is_vararg = self.VARARG_HASARG + self.VARARG_NEEDSARG
                    f.is_vararg = f.is_vararg + self.VARARG_ISVARARG
                else
                    luaX:syntaxerror(ls, '<name> or ' .. self:LUA_QL('...') .. ' expected')
                end
            until f.is_vararg ~= 0 or not self:testnext(ls, ',')
        end

        self:adjustlocalvars(ls, nparams)

        f.numparams = fs.nactvar - (f.is_vararg % self.HASARG_MASK)

        luaK:reserveregs(fs, fs.nactvar)
    end
    function luaY:body(ls, e, needself, line)
        local new_fs = {}

        new_fs.upvalues = {}
        new_fs.actvar = {}

        self:open_func(ls, new_fs)

        new_fs.f.lineDefined = line

        self:checknext(ls, '(')

        if needself then
            self:new_localvarliteral(ls, 'self', 0)
            self:adjustlocalvars(ls, 1)
        end

        self:parlist(ls)
        self:checknext(ls, ')')
        self:chunk(ls)

        new_fs.f.lastlinedefined = ls.linenumber

        self:check_match(ls, 'TK_END', 'TK_FUNCTION', line)
        self:close_func(ls)
        self:pushclosure(ls, new_fs, e)
    end
    function luaY:explist1(ls, v)
        local n = 1

        self:expr(ls, v)

        while self:testnext(ls, ',') do
            luaK:exp2nextreg(ls.fs, v)
            self:expr(ls, v)

            n = n + 1
        end

        return n
    end
    function luaY:funcargs(ls, f)
        local fs = ls.fs
        local args = {}
        local nparams
        local line = ls.linenumber
        local c = ls.t.token

        if c == '(' then
            if line ~= ls.lastline then
                luaX:syntaxerror(ls, 'ambiguous syntax (function call x new statement)')
            end

            luaX:next(ls)

            if ls.t.token == ')' then
                args.k = 'VVOID'
            else
                self:explist1(ls, args)
                luaK:setmultret(fs, args)
            end

            self:check_match(ls, ')', '(', line)
        elseif c == '{' then
            self:constructor(ls, args)
        elseif c == 'TK_STRING' then
            self:codestring(ls, args, ls.t.seminfo)
            luaX:next(ls)
        else
            luaX:syntaxerror(ls, 'function arguments expected')

            return
        end

        assert(f.k == 'VNONRELOC')

        local base = f.info

        if self:hasmultret(args.k) then
            nparams = self.LUA_MULTRET
        else
            if args.k ~= 'VVOID' then
                luaK:exp2nextreg(fs, args)
            end

            nparams = fs.freereg - (base + 1)
        end

        self:init_exp(f, 'VCALL', luaK:codeABC(fs, 'OP_CALL', base, nparams + 1, 2))
        luaK:fixline(fs, line)

        fs.freereg = base + 1
    end
    function luaY:prefixexp(ls, v)
        local c = ls.t.token

        if c == '(' then
            local line = ls.linenumber

            luaX:next(ls)
            self:expr(ls, v)
            self:check_match(ls, ')', '(', line)
            luaK:dischargevars(ls.fs, v)
        elseif c == 'TK_NAME' then
            self:singlevar(ls, v)
        else
            luaX:syntaxerror(ls, 'unexpected symbol')
        end

        return
    end
    function luaY:primaryexp(ls, v)
        local fs = ls.fs

        self:prefixexp(ls, v)

        while true do
            local c = ls.t.token

            if c == '.' then
                self:field(ls, v)
            elseif c == '[' then
                local key = {}

                luaK:exp2anyreg(fs, v)
                self:yindex(ls, key)
                luaK:indexed(fs, v, key)
            elseif c == ':' then
                local key = {}

                luaX:next(ls)
                self:checkname(ls, key)
                luaK:_self(fs, v, key)
                self:funcargs(ls, v)
            elseif c == '(' or c == 'TK_STRING' or c == '{' then
                luaK:exp2nextreg(fs, v)
                self:funcargs(ls, v)
            else
                return
            end
        end
    end
    function luaY:simpleexp(ls, v)
        local c = ls.t.token

        if c == 'TK_NUMBER' then
            self:init_exp(v, 'VKNUM', 0)

            v.nval = ls.t.seminfo
        elseif c == 'TK_STRING' then
            self:codestring(ls, v, ls.t.seminfo)
        elseif c == 'TK_NIL' then
            self:init_exp(v, 'VNIL', 0)
        elseif c == 'TK_TRUE' then
            self:init_exp(v, 'VTRUE', 0)
        elseif c == 'TK_FALSE' then
            self:init_exp(v, 'VFALSE', 0)
        elseif c == 'TK_DOTS' then
            local fs = ls.fs

            self:check_condition(ls, fs.f.is_vararg ~= 0, 'cannot use ' .. self:LUA_QL('...') .. ' outside a vararg function')

            local is_vararg = fs.f.is_vararg

            if is_vararg >= self.VARARG_NEEDSARG then
                fs.f.is_vararg = is_vararg - self.VARARG_NEEDSARG
            end

            self:init_exp(v, 'VVARARG', luaK:codeABC(fs, 'OP_VARARG', 0, 1, 0))
        elseif c == '{' then
            self:constructor(ls, v)

            return
        elseif c == 'TK_FUNCTION' then
            luaX:next(ls)
            self:body(ls, v, false, ls.linenumber)

            return
        else
            self:primaryexp(ls, v)

            return
        end

        luaX:next(ls)
    end
    function luaY:getunopr(op)
        if op == 'TK_NOT' then
            return 'OPR_NOT'
        elseif op == '-' then
            return 'OPR_MINUS'
        elseif op == '#' then
            return 'OPR_LEN'
        else
            return 'OPR_NOUNOPR'
        end
    end

    luaY.getbinopr_table = {
        ['+'] = 'OPR_ADD',
        ['-'] = 'OPR_SUB',
        ['*'] = 'OPR_MUL',
        ['/'] = 'OPR_DIV',
        ['%'] = 'OPR_MOD',
        ['^'] = 'OPR_POW',
        ['TK_CONCAT'] = 'OPR_CONCAT',
        ['TK_NE'] = 'OPR_NE',
        ['TK_EQ'] = 'OPR_EQ',
        ['<'] = 'OPR_LT',
        ['TK_LE'] = 'OPR_LE',
        ['>'] = 'OPR_GT',
        ['TK_GE'] = 'OPR_GE',
        ['TK_AND'] = 'OPR_AND',
        ['TK_OR'] = 'OPR_OR',
    }

    function luaY:getbinopr(op)
        local opr = self.getbinopr_table[op]

        if opr then
            return opr
        else
            return 'OPR_NOBINOPR'
        end
    end

    luaY.COMPOUND_OP_TRANSLATE = {
        TK_ASSIGN_ADD = 'OP_ADD',
        TK_ASSIGN_SUB = 'OP_SUB',
        TK_ASSIGN_MUL = 'OP_MUL',
        TK_ASSIGN_DIV = 'OP_DIV',
        TK_ASSIGN_MOD = 'OP_MOD',
        TK_ASSIGN_POW = 'OP_POW',
    }

    function luaY:getcompopr(op)
        local opr = self.COMPOUND_OP_TRANSLATE[op]

        if opr then
            return opr
        else
            return 'OP_NOCOMOPR'
        end
    end

    luaY.priority = {
        {6, 6},
        {6, 6},
        {7, 7},
        {7, 7},
        {7, 7},
        {10, 9},
        {5, 4},
        {3, 3},
        {3, 3},
        {3, 3},
        {3, 3},
        {3, 3},
        {3, 3},
        {2, 2},
        {1, 1},
    }
    luaY.UNARY_PRIORITY = 8

    function luaY:subexpr(ls, v, limit)
        self:enterlevel(ls)

        local uop = self:getunopr(ls.t.token)

        if uop ~= 'OPR_NOUNOPR' then
            luaX:next(ls)
            self:subexpr(ls, v, self.UNARY_PRIORITY)
            luaK:prefix(ls.fs, uop, v)
        else
            self:simpleexp(ls, v)
        end

        local op = self:getbinopr(ls.t.token)

        while op ~= 'OPR_NOBINOPR' and self.priority[luaK.BinOpr[op] + 1][1] > limit do
            local v2 = {}

            luaX:next(ls)
            luaK:infix(ls.fs, op, v)

            local nextop = self:subexpr(ls, v2, self.priority[luaK.BinOpr[op] + 1][2])

            luaK:posfix(ls.fs, op, v, v2)

            op = nextop
        end

        self:leavelevel(ls)

        return op
    end
    function luaY:expr(ls, v)
        self:subexpr(ls, v, 0)
    end
    function luaY:block_follow(token)
        if token == 'TK_ELSE' or token == 'TK_ELSEIF' or token == 'TK_END' or token == 'TK_UNTIL' or token == 'TK_EOS' then
            return true
        else
            return false
        end
    end
    function luaY:block(ls)
        local fs = ls.fs
        local bl = {}

        self:enterblock(fs, bl, false)
        self:chunk(ls)
        assert(bl.breaklist == luaK.NO_JUMP)
        self:leaveblock(fs)
    end
    function luaY:check_conflict(ls, lh, v)
        local fs = ls.fs
        local extra = fs.freereg
        local conflict = false

        while lh do
            if lh.v.k == 'VINDEXED' then
                if lh.v.info == v.info then
                    conflict = true
                    lh.v.info = extra
                end
                if lh.v.aux == v.info then
                    conflict = true
                    lh.v.aux = extra
                end
            end

            lh = lh.prev
        end

        if conflict then
            luaK:codeABC(fs, 'OP_MOVE', fs.freereg, v.info, 0)
            luaK:reserveregs(fs, 1)
        end
    end
    function luaY:assignment(ls, lh, nvars)
        local e = {}
        local c = lh.v.k

        self:check_condition(ls, c == 'VLOCAL' or c == 'VUPVAL' or c == 'VGLOBAL' or c == 'VINDEXED', 'syntax error')

        if self:testnext(ls, ',') then
            local nv = {}

            nv.v = {}
            nv.prev = lh

            self:primaryexp(ls, nv.v)

            if nv.v.k == 'VLOCAL' then
                self:check_conflict(ls, lh, nv.v)
            end

            self:checklimit(ls.fs, nvars, self.LUAI_MAXCCALLS - ls.L.nCcalls, 'variables in assignment')
            self:assignment(ls, nv, nvars + 1)
        else
            local compOpr = self:getcompopr(ls.t.token)

            if compOpr ~= 'OP_NOCOMOPR' then
                luaX:next(ls)
            else
                self:checknext(ls, '=')
            end

            local nexps = self:explist1(ls, e)

            if nexps ~= nvars then
                self:adjust_assign(ls, nvars, nexps, e)

                if nexps > nvars then
                    ls.fs.freereg = ls.fs.freereg - (nexps - nvars)
                end
            else
                luaK:setoneret(ls.fs, e)

                if compOpr ~= 'OP_NOCOMOPR' then
                    luaK:exp2val(ls.fs, lh.v)
                    luaK:exp2val(ls.fs, e)
                    luaK:codearith(ls.fs, compOpr, lh.v, e)
                end

                luaK:storevar(ls.fs, lh.v, e)

                return
            end
        end

        self:init_exp(e, 'VNONRELOC', ls.fs.freereg - 1)
        luaK:storevar(ls.fs, lh.v, e)
    end
    function luaY:cond(ls)
        local v = {}

        self:expr(ls, v)

        if v.k == 'VNIL' then
            v.k = 'VFALSE'
        end

        luaK:goiftrue(ls.fs, v)

        return v.f
    end
    function luaY:breakstat(ls)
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
            luaX:syntaxerror(ls, 'no loop to break')
        end
        if upval then
            luaK:codeABC(fs, 'OP_CLOSE', bl.nactvar, 0, 0)
        end

        bl.breaklist = luaK:concat(fs, bl.breaklist, luaK:jump(fs))
    end
    function luaY:continuestat(ls)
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
            luaX:syntaxerror(ls, 'no loop to continue')
        end
        if upval then
            luaK:codeABC(fs, 'OP_CLOSE', bl.nactvar, 0, 0)
        end

        luaK:codeAsBx(fs, 'OP_JMP', 0, bl.breaklist.previous)
    end
    function luaY:whilestat(ls, line)
        local fs = ls.fs
        local bl = {}

        luaX:next(ls)

        local whileinit = luaK:getlabel(fs)
        local condexit = self:cond(ls)

        self:enterblock(fs, bl, true)
        self:checknext(ls, 'TK_DO')
        self:block(ls)
        luaK:patchlist(fs, luaK:jump(fs), whileinit)
        self:check_match(ls, 'TK_END', 'TK_WHILE', line)
        self:leaveblock(fs)
        luaK:patchtohere(fs, condexit)
    end
    function luaY:repeatstat(ls, line)
        local fs = ls.fs
        local repeat_init = luaK:getlabel(fs)
        local bl1, bl2 = {}, {}

        self:enterblock(fs, bl1, true)
        self:enterblock(fs, bl2, false)
        luaX:next(ls)
        self:chunk(ls)
        self:check_match(ls, 'TK_UNTIL', 'TK_REPEAT', line)

        local condexit = self:cond(ls)

        if not bl2.upval then
            self:leaveblock(fs)
            luaK:patchlist(ls.fs, condexit, repeat_init)
        else
            self:breakstat(ls)
            luaK:patchtohere(ls.fs, condexit)
            self:leaveblock(fs)
            luaK:patchlist(ls.fs, luaK:jump(fs), repeat_init)
        end

        self:leaveblock(fs)
    end
    function luaY:exp1(ls)
        local e = {}

        self:expr(ls, e)

        local k = e.k

        luaK:exp2nextreg(ls.fs, e)

        return k
    end
    function luaY:forbody(ls, base, line, nvars, isnum)
        local bl = {}
        local fs = ls.fs

        self:adjustlocalvars(ls, 3)
        self:checknext(ls, 'TK_DO')

        local prep = isnum and luaK:codeAsBx(fs, 'OP_FORPREP', base, luaK.NO_JUMP) or luaK:jump(fs)

        self:enterblock(fs, bl, false)
        self:adjustlocalvars(ls, nvars)
        luaK:reserveregs(fs, nvars)
        self:block(ls)
        self:leaveblock(fs)
        luaK:patchtohere(fs, prep)

        local endfor = isnum and luaK:codeAsBx(fs, 'OP_FORLOOP', base, luaK.NO_JUMP) or luaK:codeABC(fs, 'OP_TFORLOOP', base, 0, nvars)

        luaK:fixline(fs, line)
        luaK:patchlist(fs, isnum and endfor or luaK:jump(fs), prep + 1)
    end
    function luaY:fornum(ls, varname, line)
        local fs = ls.fs
        local base = fs.freereg

        self:new_localvarliteral(ls, '(for index)', 0)
        self:new_localvarliteral(ls, '(for limit)', 1)
        self:new_localvarliteral(ls, '(for step)', 2)
        self:new_localvar(ls, varname, 3)
        self:checknext(ls, '=')
        self:exp1(ls)
        self:checknext(ls, ',')
        self:exp1(ls)

        if self:testnext(ls, ',') then
            self:exp1(ls)
        else
            luaK:codeABx(fs, 'OP_LOADK', fs.freereg, luaK:numberK(fs, 1))
            luaK:reserveregs(fs, 1)
        end

        self:forbody(ls, base, line, 1, true)
    end
    function luaY:forlist(ls, indexname)
        local fs = ls.fs
        local e = {}
        local nvars = 0
        local base = fs.freereg

        self:new_localvarliteral(ls, '(for generator)', nvars)

        nvars = nvars + 1

        self:new_localvarliteral(ls, '(for state)', nvars)

        nvars = nvars + 1

        self:new_localvarliteral(ls, '(for control)', nvars)

        nvars = nvars + 1

        self:new_localvar(ls, indexname, nvars)

        nvars = nvars + 1

        while self:testnext(ls, ',') do
            self:new_localvar(ls, self:str_checkname(ls), nvars)

            nvars = nvars + 1
        end

        self:checknext(ls, 'TK_IN')

        local line = ls.linenumber

        self:adjust_assign(ls, 3, self:explist1(ls, e), e)
        luaK:checkstack(fs, 3)
        self:forbody(ls, base, line, nvars - 3, false)
    end
    function luaY:forstat(ls, line)
        local fs = ls.fs
        local bl = {}

        self:enterblock(fs, bl, true)
        luaX:next(ls)

        local varname = self:str_checkname(ls)
        local c = ls.t.token

        if c == '=' then
            self:fornum(ls, varname, line)
        elseif c == ',' or c == 'TK_IN' then
            self:forlist(ls, varname)
        else
            luaX:syntaxerror(ls, self:LUA_QL('=') .. ' or ' .. self:LUA_QL('in') .. ' expected')
        end

        self:check_match(ls, 'TK_END', 'TK_FOR', line)
        self:leaveblock(fs)
    end
    function luaY:test_then_block(ls)
        luaX:next(ls)

        local condexit = self:cond(ls)

        self:checknext(ls, 'TK_THEN')
        self:block(ls)

        return condexit
    end
    function luaY:ifstat(ls, line)
        local fs = ls.fs
        local escapelist = luaK.NO_JUMP
        local flist = self:test_then_block(ls)

        while ls.t.token == 'TK_ELSEIF' do
            escapelist = luaK:concat(fs, escapelist, luaK:jump(fs))

            luaK:patchtohere(fs, flist)

            flist = self:test_then_block(ls)
        end

        if ls.t.token == 'TK_ELSE' then
            escapelist = luaK:concat(fs, escapelist, luaK:jump(fs))

            luaK:patchtohere(fs, flist)
            luaX:next(ls)
            self:block(ls)
        else
            escapelist = luaK:concat(fs, escapelist, flist)
        end

        luaK:patchtohere(fs, escapelist)
        self:check_match(ls, 'TK_END', 'TK_IF', line)
    end
    function luaY:localfunc(ls)
        local v, b = {}, {}
        local fs = ls.fs

        self:new_localvar(ls, self:str_checkname(ls), 0)
        self:init_exp(v, 'VLOCAL', fs.freereg)
        luaK:reserveregs(fs, 1)
        self:adjustlocalvars(ls, 1)
        self:body(ls, b, false, ls.linenumber)
        luaK:storevar(fs, v, b)

        self:getlocvar(fs, fs.nactvar - 1).startpc = fs.pc
    end
    function luaY:localstat(ls)
        local nvars = 0
        local nexps
        local e = {}

        repeat
            self:new_localvar(ls, self:str_checkname(ls), nvars)

            nvars = nvars + 1
        until not self:testnext(ls, ',')

        if self:testnext(ls, '=') then
            nexps = self:explist1(ls, e)
        else
            e.k = 'VVOID'
            nexps = 0
        end

        self:adjust_assign(ls, nvars, nexps, e)
        self:adjustlocalvars(ls, nvars)
    end
    function luaY:funcname(ls, v)
        local needself = false

        self:singlevar(ls, v)

        while ls.t.token == '.' do
            self:field(ls, v)
        end

        if ls.t.token == ':' then
            needself = true

            self:field(ls, v)
        end

        return needself
    end
    function luaY:funcstat(ls, line)
        local v, b = {}, {}

        luaX:next(ls)

        local needself = self:funcname(ls, v)

        self:body(ls, b, needself, line)
        luaK:storevar(ls.fs, v, b)
        luaK:fixline(ls.fs, line)
    end
    function luaY:exprstat(ls)
        local fs = ls.fs
        local v = {}

        v.v = {}

        self:primaryexp(ls, v.v)

        if v.v.k == 'VCALL' then
            luaP:SETARG_C(luaK:getcode(fs, v.v), 1)
        else
            v.prev = nil

            self:assignment(ls, v, 1)
        end
    end
    function luaY:retstat(ls)
        local fs = ls.fs
        local e = {}
        local first, nret

        luaX:next(ls)

        if self:block_follow(ls.t.token) or ls.t.token == ';' then
            first, nret = 0, 0
        else
            nret = self:explist1(ls, e)

            if self:hasmultret(e.k) then
                luaK:setmultret(fs, e)

                if e.k == 'VCALL' and nret == 1 then
                    luaP:SET_OPCODE(luaK:getcode(fs, e), 'OP_TAILCALL')
                    assert(luaP:GETARG_A(luaK:getcode(fs, e)) == fs.nactvar)
                end

                first = fs.nactvar
                nret = self.LUA_MULTRET
            else
                if nret == 1 then
                    first = luaK:exp2anyreg(fs, e)
                else
                    luaK:exp2nextreg(fs, e)

                    first = fs.nactvar

                    assert(nret == fs.freereg - first)
                end
            end
        end

        luaK:ret(fs, first, nret)
    end
    function luaY:statement(ls)
        local line = ls.linenumber
        local c = ls.t.token

        if c == 'TK_IF' then
            self:ifstat(ls, line)

            return false
        elseif c == 'TK_WHILE' then
            self:whilestat(ls, line)

            return false
        elseif c == 'TK_DO' then
            luaX:next(ls)
            self:block(ls)
            self:check_match(ls, 'TK_END', 'TK_DO', line)

            return false
        elseif c == 'TK_FOR' then
            self:forstat(ls, line)

            return false
        elseif c == 'TK_REPEAT' then
            self:repeatstat(ls, line)

            return false
        elseif c == 'TK_FUNCTION' then
            self:funcstat(ls, line)

            return false
        elseif c == 'TK_LOCAL' then
            luaX:next(ls)

            if self:testnext(ls, 'TK_FUNCTION') then
                self:localfunc(ls)
            else
                self:localstat(ls)
            end

            return false
        elseif c == 'TK_RETURN' then
            self:retstat(ls)

            return true
        elseif c == 'TK_BREAK' then
            luaX:next(ls)
            self:breakstat(ls)

            return true
        elseif c == 'TK_CONTINUE' then
            luaX:next(ls)
            self:continuestat(ls)

            return true
        else
            self:exprstat(ls)

            return false
        end
    end
    function luaY:chunk(ls)
        local islast = false

        self:enterlevel(ls)

        while not islast and not self:block_follow(ls.t.token) do
            islast = self:statement(ls)

            self:testnext(ls, ';')
            assert(ls.fs.f.maxstacksize >= ls.fs.freereg and ls.fs.freereg >= ls.fs.nactvar)

            ls.fs.freereg = ls.fs.nactvar
        end

        self:leavelevel(ls)
    end

    return luaY
end
defs['VM/LuaZ'] = function(script, require)
    local luaZ = {}

    function luaZ:make_getS(buff)
        local b = buff

        return function()
            if not b then
                return nil
            end

            local data = b

            b = nil

            return data
        end
    end
    function luaZ:make_getF(filename)
        local LUAL_BUFFERSIZE = 512
        local h = type(filename) == 'string' and io.open(filename, 'r') or filename

        if not h then
            return nil
        end

        return function()
            if not h or io.type(h) == 'closed file' then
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
    function luaZ:init(reader, data, name)
        if not reader then
            return
        end

        local z = {}

        z.reader = reader
        z.data = data or ''
        z.name = name

        if not data or data == '' then
            z.n = 0
        else
            z.n = #data
        end

        z.p = 0

        return z
    end
    function luaZ:fill(z)
        local buff = z.reader()

        z.data = buff

        if not buff or buff == '' then
            return 'EOZ'
        end

        z.n, z.p = #buff - 1, 1

        return string.sub(buff, 1, 1)
    end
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
defs['VM/VirtualEnv'] = function(script, require)
    local vEnv = getfenv()

    vEnv.script = nil

    return function()
        return vEnv
    end
end
defs['VM/FiOne'] = function(script, require)
    local lua_wrap_state
    local stm_lua_func
    local FIELDS_PER_FLUSH = 50
    local OPCODE_RM = {
        [22] = 18,
        [31] = 8,
        [33] = 28,
        [0] = 3,
        [1] = 13,
        [2] = 23,
        [26] = 33,
        [12] = 1,
        [13] = 6,
        [14] = 10,
        [15] = 16,
        [16] = 20,
        [17] = 26,
        [18] = 30,
        [19] = 36,
        [3] = 0,
        [4] = 2,
        [5] = 4,
        [6] = 7,
        [7] = 9,
        [8] = 12,
        [9] = 14,
        [10] = 17,
        [20] = 19,
        [21] = 22,
        [23] = 24,
        [24] = 27,
        [25] = 29,
        [27] = 32,
        [32] = 34,
        [34] = 37,
        [11] = 5,
        [28] = 11,
        [29] = 15,
        [30] = 21,
        [35] = 25,
        [36] = 31,
        [37] = 35,
    }
    local OPCODE_T = {
        [0] = 'ABC',
        'ABx',
        'ABC',
        'ABC',
        'ABC',
        'ABx',
        'ABC',
        'ABx',
        'ABC',
        'ABC',
        'ABC',
        'ABC',
        'ABC',
        'ABC',
        'ABC',
        'ABC',
        'ABC',
        'ABC',
        'ABC',
        'ABC',
        'ABC',
        'ABC',
        'AsBx',
        'ABC',
        'ABC',
        'ABC',
        'ABC',
        'ABC',
        'ABC',
        'ABC',
        'ABC',
        'AsBx',
        'AsBx',
        'ABC',
        'ABC',
        'ABC',
        'ABx',
        'ABC',
    }
    local OPCODE_M = {
        [0] = {
            b = 'OpArgR',
            c = 'OpArgN',
        },
        {
            b = 'OpArgK',
            c = 'OpArgN',
        },
        {
            b = 'OpArgU',
            c = 'OpArgU',
        },
        {
            b = 'OpArgR',
            c = 'OpArgN',
        },
        {
            b = 'OpArgU',
            c = 'OpArgN',
        },
        {
            b = 'OpArgK',
            c = 'OpArgN',
        },
        {
            b = 'OpArgR',
            c = 'OpArgK',
        },
        {
            b = 'OpArgK',
            c = 'OpArgN',
        },
        {
            b = 'OpArgU',
            c = 'OpArgN',
        },
        {
            b = 'OpArgK',
            c = 'OpArgK',
        },
        {
            b = 'OpArgU',
            c = 'OpArgU',
        },
        {
            b = 'OpArgR',
            c = 'OpArgK',
        },
        {
            b = 'OpArgK',
            c = 'OpArgK',
        },
        {
            b = 'OpArgK',
            c = 'OpArgK',
        },
        {
            b = 'OpArgK',
            c = 'OpArgK',
        },
        {
            b = 'OpArgK',
            c = 'OpArgK',
        },
        {
            b = 'OpArgK',
            c = 'OpArgK',
        },
        {
            b = 'OpArgK',
            c = 'OpArgK',
        },
        {
            b = 'OpArgR',
            c = 'OpArgN',
        },
        {
            b = 'OpArgR',
            c = 'OpArgN',
        },
        {
            b = 'OpArgR',
            c = 'OpArgN',
        },
        {
            b = 'OpArgR',
            c = 'OpArgR',
        },
        {
            b = 'OpArgR',
            c = 'OpArgN',
        },
        {
            b = 'OpArgK',
            c = 'OpArgK',
        },
        {
            b = 'OpArgK',
            c = 'OpArgK',
        },
        {
            b = 'OpArgK',
            c = 'OpArgK',
        },
        {
            b = 'OpArgR',
            c = 'OpArgU',
        },
        {
            b = 'OpArgR',
            c = 'OpArgU',
        },
        {
            b = 'OpArgU',
            c = 'OpArgU',
        },
        {
            b = 'OpArgU',
            c = 'OpArgU',
        },
        {
            b = 'OpArgU',
            c = 'OpArgN',
        },
        {
            b = 'OpArgR',
            c = 'OpArgN',
        },
        {
            b = 'OpArgR',
            c = 'OpArgN',
        },
        {
            b = 'OpArgN',
            c = 'OpArgU',
        },
        {
            b = 'OpArgU',
            c = 'OpArgU',
        },
        {
            b = 'OpArgN',
            c = 'OpArgN',
        },
        {
            b = 'OpArgU',
            c = 'OpArgN',
        },
        {
            b = 'OpArgU',
            c = 'OpArgN',
        },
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

    local function rd_int(src, s, e)
        return intiger_types[e - s](src, s)
    end
    local function big_endian(callback, byte_count)
        return function(src, s, e)
            local e, write = (e or byte_count) * 8, intiger_write_type[e]

            write(src, s, bit32.rshift(bit32.byteswap(rd_int(src, s, e)), 32 - e))

            local n2 = callback(src, s)

            write(src, s, bit32.rshift(bit32.byteswap(rd_int(src, s, e)), 32 - e))

            return n2
        end
    end

    local float_types = {
        [4] = {
            little = buffer.readf32,
            big = big_endian(buffer.readf32),
        },
        [8] = {
            little = buffer.readf64,
            big = big_endian(buffer.readf64),
        },
    }

    local function stm_byte(S)
        local idx = S.index
        local bt = buffer.readu8(S.source, idx)

        S.index = idx + 1

        return bt
    end
    local function stm_string(S, len)
        local str = buffer.readstring(S.source, S.index, len)

        S.index = S.index + len

        return str
    end
    local function stm_lstring(S)
        local len = S:s_szt()
        local str

        if len ~= 0 then
            str = string.sub(stm_string(S, len), 1, -2)
        end

        return str
    end
    local function cst_int_rdr(len, func)
        return function(S)
            local pos = S.index + len
            local int = func(S.source, S.index, pos)

            S.index = pos

            return int
        end
    end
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
            local op = bit32.band(ins, 0x3f)
            local args = OPCODE_T[op]
            local mode = OPCODE_M[op]
            local data = {
                value = ins,
                op = OPCODE_RM[op],
                A = bit32.band(bit32.rshift(ins, 6), 0xff),
            }

            if args == 'ABC' then
                data.B = bit32.band(bit32.rshift(ins, 23), 0x1ff)
                data.C = bit32.band(bit32.rshift(ins, 14), 0x1ff)
                data.is_KB = mode.b == 'OpArgK' and data.B > 0xff
                data.is_KC = mode.c == 'OpArgK' and data.C > 0xff

                if op == 10 then
                    local e = bit32.band(bit32.rshift(data.B, 3), 31)

                    if e == 0 then
                        data.const = data.B
                    else
                        data.const = bit32.lshift(bit32.band(data.B, 7) + 8, e - 1)
                    end
                end
            elseif args == 'ABx' then
                data.Bx = bit32.band(bit32.rshift(ins, 14), 0x3ffff)
                data.is_K = mode.b == 'OpArgK'
            elseif args == 'AsBx' then
                data.sBx = bit32.band(bit32.rshift(ins, 14), 0x3ffff) - 131071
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

            list[i] = k
        end

        return list
    end
    local function stm_sub_list(S, src)
        local len = S:s_int()
        local list = table.create(len)

        for i = 1, len do
            list[i] = stm_lua_func(S, src)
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
            list[i] = {
                varname = stm_lstring(S),
                startpc = S:s_int(),
                endpc = S:s_int(),
            }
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
        local src = stm_lstring(S) or psrc

        proto.source = src

        S:s_int()
        S:s_int()

        proto.num_upval = stm_byte(S)
        proto.num_param = stm_byte(S)
        proto.is_vararg = stm_byte(S)
        proto.max_stack = stm_byte(S)
        proto.code = stm_inst_list(S)
        proto.const = stm_const_list(S)
        proto.subs = stm_sub_list(S, src)
        proto.lines = stm_line_list(S)

        stm_loc_list(S)
        stm_upval_list(S)

        proto.needs_arg = bit32.band(proto.is_vararg, 0x5) == 0x5

        for _, v in ipairs(proto.code)do
            if v.is_K then
                v.const = proto.const[v.Bx + 1]
            else
                if v.is_KB then
                    v.const_B = proto.const[v.B - 0xff]
                end
                if v.is_KC then
                    v.const_C = proto.const[v.C - 0xff]
                end
            end
        end

        return proto
    end

    local function lua_bc_to_state(src)
        local rdr_func
        local little
        local size_int
        local size_szt
        local size_ins
        local size_num
        local flag_int
        local stream = {
            index = 0,
            source = typeof(src) == 'buffer' and src or buffer.fromstring(src),
        }

        assert(stm_string(stream, 4) == '\27Lua', 'invalid Lua signature')
        assert(stm_byte(stream) == 0x51, 'invalid Lua version')
        assert(stm_byte(stream) == 0, 'invalid Lua format')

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
            stream.s_num = cst_flt_rdr(size_num, float_types[size_num][little and 'little' or 'big'])
        else
            error('unsupported float size')
        end

        return stm_lua_func(stream, '@virtual')
    end
    local function close_lua_upvalues(list, index)
        for i, uv in pairs(list)do
            if uv.index >= index then
                uv.value = uv.store[uv.index]
                uv.store = uv
                uv.index = 'value'
                list[i] = nil
            end
        end
    end
    local function open_lua_upvalue(list, index, memory)
        local prev = list[index]

        if not prev then
            prev = {
                index = index,
                store = memory,
            }
            list[index] = prev
        end

        return prev
    end
    local function on_lua_error(failed, err)
        local src = failed.source
        local line = failed.lines[failed.pc - 1]

        error(string.format('%s:%i: %s', src, line, err), 0)
    end

    local isClient, actorContainer

    local function new_threaded_closure(proto, env, upval)
        isClient = isClient or game:GetService('RunService'):IsClient()
        actorContainer = actorContainer or script

        local actor = Instance.new('Actor')
        local clone = script:Clone()
        local runner = script[isClient and 'LocalRunner' or 'Runner']:Clone()
        local event = Instance.new('BindableEvent')
        local tag = 0

        for _, v in clone:GetChildren()do
            if v:IsA('Actor') then
                v:Destroy()
            end
        end

        event.Name = 'ReturnPass'
        event.Parent = runner
        clone.Parent = runner
        runner.Disabled = false
        runner.Parent = actor
        actor.Name = 'MultithreadRunner_' .. tostring(math.random())
        actor.Parent = actorContainer

        task.defer(actor.SendMessage, actor, 'wrap_state', proto, env, upval)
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

            task.defer(actor.SendMessage, actor, 'run_callback', currentTag, ...)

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
                            for i = inst.A, inst.B do
                                memory[i] = nil
                            end
                        elseif op > 1 then
                            local uv = upvals[inst.B]

                            memory[inst.A] = uv.store[uv.index]
                        else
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
                                memory[inst.A] = env[inst.const]
                            end
                        elseif op > 6 then
                            local index

                            if inst.is_KC then
                                index = inst.const_C
                            else
                                index = memory[inst.C]
                            end

                            memory[inst.A] = memory[inst.B][index]
                        else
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
                    else
                        memory[inst.A] = memory[inst.B]
                    end
                elseif op > 8 then
                    if op < 13 then
                        if op < 10 then
                            env[inst.const] = memory[inst.A]
                        elseif op > 10 then
                            if op < 12 then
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
                                local uv = upvals[inst.B]

                                uv.store[uv.index] = memory[inst.A]
                            end
                        else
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
                            memory[inst.A] = table.create(inst.const)
                        else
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
                        memory[inst.A] = inst.const
                    end
                else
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
                            memory[inst.A] = #memory[inst.B]
                        elseif op > 20 then
                            if op < 22 then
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
                                local B, C = inst.B, inst.C
                                local success, str = pcall(table.concat, memory, '', B, C)

                                if not success then
                                    str = memory[B]

                                    for i = B + 1, C do
                                        str = str .. memory[i]
                                    end
                                end

                                memory[inst.A] = str
                            end
                        else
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
                                close_lua_upvalues(open_list, inst.A)
                            else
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
                        memory[inst.A] = inst.B ~= 0

                        if inst.C ~= 0 then
                            pc = pc + 1
                        end
                    end
                elseif op > 28 then
                    if op < 33 then
                        if op < 30 then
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
                                local sub = subs[inst.Bx + 1]
                                local nups = sub.num_upval
                                local uvlist

                                if nups ~= 0 then
                                    uvlist = table.create(nups - 1)

                                    for i = 1, nups do
                                        local pseudo = code[pc + i - 1]

                                        if pseudo.op == OPCODE_RM[0] then
                                            uvlist[i - 1] = open_lua_upvalue(open_list, pseudo.B, memory)
                                        elseif pseudo.op == OPCODE_RM[4] then
                                            uvlist[i - 1] = upvals[pseudo.B]
                                        end
                                    end

                                    pc = pc + nups
                                end

                                memory[inst.A] = (sub.source and string.sub(sub.source, 1, 39) == 'SUPER_SECRET_ADONIS_MULTITHREAD_PREFIX_') and new_threaded_closure(sub, env, uvlist) or lua_wrap_state(sub, env, uvlist)
                            else
                                local A = inst.A
                                local B = inst.B

                                if (not memory[B]) ~= (inst.C ~= 0) then
                                    memory[A] = memory[B]
                                    pc = pc + code[pc].sBx
                                end

                                pc = pc + 1
                            end
                        else
                            memory[inst.A] = -memory[inst.B]
                        end
                    elseif op > 33 then
                        if op < 36 then
                            if op > 34 then
                                local A = inst.A
                                local len = inst.B

                                if len == 0 then
                                    len = vararg.len
                                    top_index = A + len - 1
                                end

                                table.move(vararg.list, 1, len, A, memory)
                            else
                                local A = inst.A
                                local init, limit, step

                                init = assert(tonumber(memory[A]), '`for` initial value must be a number')
                                limit = assert(tonumber(memory[A + 1]), '`for` limit must be a number')
                                step = assert(tonumber(memory[A + 2]), '`for` step must be a number')
                                memory[A] = init - step
                                memory[A + 1] = limit
                                memory[A + 2] = step
                                pc = pc + inst.sBx
                            end
                        elseif op > 36 then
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
                            memory[inst.A] = not memory[inst.B]
                        end
                    else
                        if (not memory[inst.A]) ~= (inst.C ~= 0) then
                            pc = pc + code[pc].sBx
                        end

                        pc = pc + 1
                    end
                else
                    local A = inst.A
                    local func = memory[A]
                    local state = memory[A + 1]
                    local index = memory[A + 2]
                    local base = A + 3
                    local vals

                    if not index and not state and type(func) == 'table' then
                        local metatable = pcall(getmetatable, func) and getmetatable(func)

                        if not (type(metatable) == 'table' and rawget(metatable, '__call')) then
                            func, state, index = (type(metatable) == 'table' and rawget(metatable, '__iter') or next), func, nil
                            memory[A], memory[A + 1], memory[A + 2] = func, state, index
                        end
                    end

                    vals = {
                        func(state, index),
                    }

                    table.move(vals, 1, inst.C, base, memory)

                    if memory[base] ~= nil then
                        memory[A + 2] = memory[base]
                        pc = pc + code[pc].sBx
                    end

                    pc = pc + 1
                end
            else
                pc = pc + inst.sBx
            end

            state.pc = pc
        end
    end

    function lua_wrap_state(proto, env, upval)
        local function wrapped(...)
            local passed = table.pack(...)
            local memory = table.create(proto.max_stack)
            local vararg = {
                len = 0,
                list = {},
            }

            table.move(passed, 1, proto.num_param, 0, memory)

            if proto.num_param < passed.n then
                local start = proto.num_param + 1
                local len = passed.n - proto.num_param

                vararg.len = len

                table.move(passed, start, start + len - 1, 1, vararg.list)
            end
            if proto.needs_arg then
                memory[proto.num_param] = {
                    n = vararg.len,
                    table.unpack(vararg.list, 1, vararg.len),
                }
            end

            local state = {
                vararg = vararg,
                memory = memory,
                code = proto.code,
                subs = proto.subs,
                pc = 1,
            }
            local result = table.pack(pcall(run_lua_func, state, env, upval))

            if result[1] then
                return table.unpack(result, 2, result.n)
            else
                local failed = {
                    pc = state.pc,
                    source = proto.source,
                    lines = proto.lines,
                }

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
        __call = function(_, BCode, Env)
            return lua_wrap_state(lua_bc_to_state(BCode), Env or {})
        end,
    })
end

local NodeMT = {}

NodeMT.__index = function(self, key)
    return rawget(self, '_c')[key]
end

local function newNode(name, parent)
    local n = setmetatable({
        Name = name,
        Parent = parent,
        _c = {},
    }, NodeMT)

    if parent then
        rawget(parent, '_c')[name] = n
    end

    return n
end

local root = newNode('zLoader', nil)

for path, fn in pairs(defs)do
    local node = root

    if path ~= '' then
        for _, part in ipairs(string.split(path, '/'))do
            node = rawget(node, '_c')[part] or newNode(part, node)
        end
    end

    rawset(node, '_fn', fn)
end

local cache = {}
local shimRequire

shimRequire = function(target)
    if getmetatable(target) == NodeMT then
        local hit = cache[target]

        if hit then
            return hit.value
        end

        local fn = rawget(target, '_fn')

        if not fn then
            error("[zLoader bundle] '" .. tostring(target.Name) .. "' is not a module", 2)
        end

        local value = fn(target, shimRequire)

        cache[target] = {value = value}

        return value
    end

    return realRequire(target)
end

local zLoader = shimRequire(root)
local globals = getfenv()
local sourceOf = setmetatable({}, {
    __mode = 'k',
})
local resultOf = setmetatable({}, {
    __mode = 'k',
})
local vmCompile
local nativeLoadstring = false

do
    local ok, probe = pcall(function()
        return loadstring('return 1')
    end)

    nativeLoadstring = ok and type(probe) == 'function'
end

local function getVM()
    if not vmCompile then
        vmCompile = shimRequire(rawget(root, '_c').VM)
    end

    return vmCompile
end
local function compile(source, env, chunkName)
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

local virtualRequire

local function makeEnv(scriptInstance)
    return setmetatable({
        script = scriptInstance,
        require = virtualRequire,
    }, {__index = globals})
end
local function compileScript(scriptInstance)
    return compile(sourceOf[scriptInstance], makeEnv(scriptInstance), '=' .. scriptInstance:GetFullName())
end

virtualRequire = function(target)
    if typeof(target) ~= 'Instance' or not sourceOf[target] then
        return realRequire(target)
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
        error('Module code did not return exactly one value: ' .. target:GetFullName(), 2)
    end

    resultOf[target] = {value = value}

    return value
end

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

function zLoader.run(container)
    local targets = {}

    if container:IsA('Script') then
        table.insert(targets, container)
    end

    for _, descendant in ipairs(container:GetDescendants())do
        if descendant:IsA('Script') then
            table.insert(targets, descendant)
        end
    end
    for _, target in ipairs(targets)do
        local disabled = false

        pcall(function()
            disabled = target.Enabled == false
        end)

        if sourceOf[target] and not disabled then
            local fn, err = compileScript(target)

            if fn then
                task.spawn(fn)
            else
                warn('[zLoader] ' .. target:GetFullName() .. ': ' .. tostring(err))
            end
        end
    end
end

for _, name in ipairs({
    'load',
    'loadXML',
    'loadBinary',
})do
    local original = zLoader[name]

    zLoader[name] = function(data, options)
        options = options and table.clone(options) or {}

        local autoRun = options.Run == true

        options.Run = nil
        options.ScriptBuilder = options.ScriptBuilder or scriptBuilder

        local instances, report = original(data, options)

        if autoRun and instances then
            for _, instance in ipairs(instances)do
                zLoader.run(instance)
            end
        end

        return instances, report
    end
end

function zLoader.import(url, options)
    local ok, data = pcall(function()
        return game:GetService('HttpService'):GetAsync(url)
    end)

    if not ok then
        error('[zLoader] could not download ' .. url .. ': ' .. tostring(data), 2)
    end

    local instances = zLoader.load(data, options)
    local first = instances and instances[1]

    if first and first:IsA('ModuleScript') then
        return virtualRequire(first)
    end

    return instances
end

zLoader.require = virtualRequire
zLoader.loadstring = function(source, env)
    return compile(source, env or makeEnv(nil), '=zLoader')
end
shared.zLoader = zLoader

return zLoader
