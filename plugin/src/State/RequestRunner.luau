--!strict

local Base64 = require(script.Parent.Parent.Core.Base64)
local Client = require(script.Parent.Parent.Api.Client)
local Config = require(script.Parent.Parent.Config)
local LocalJournal = require(script.Parent.LocalJournal)

local RequestRunner = {}

function RequestRunner.new(pending: any, dependencies: any?)
	local deps = dependencies or {}
	local client, journal = deps.Client or Client, deps.LocalJournal or LocalJournal
	local sources: { [string]: any } = {}
	local sourceSerial = 0
	local self: any = {}
	local function failure(code: string, message: string): any
		return { ok = false, error = { code = code, message = message, status = 0 } }
	end
	local function remember(entry: any, source: any)
		source = table.clone(source)
		if source.attachment then
			local file = source.attachment
			source.attachment = table.freeze({ name = file.name, size = file.size, contents = file.contents })
		end
		sourceSerial += 1
		source.serial = sourceSerial
		sources[entry.id] = source
		local bytes = 0
		for _, value in sources do
			bytes += #(value.content or (value.attachment and value.attachment.contents) or "")
		end
		while bytes > 16 * 1024 * 1024 do
			local oldestId, oldest = nil, math.huge
			for id, value in sources do
				if value.serial < oldest then
					oldestId, oldest = id, value.serial
				end
			end
			if not oldestId then
				break
			end
			local value = sources[oldestId]
			bytes -= #(value.content or (value.attachment and value.attachment.contents) or "")
			sources[oldestId] = nil
		end
	end
	function self.create(title: string?, template: string?): (any?, string?)
		return pending.prepare("createList", { title = title, template = template })
	end
	function self.duplicate(listId: string): (any?, string?)
		return pending.prepare("duplicateList", { listId = listId })
	end
	function self.import(format: string, content: string): (any?, string?)
		if #content > 4 * 1024 * 1024 then
			return nil, "That import is too large. Files can be up to 4 MB."
		end
		local entry, problem = pending.prepare(
			"importList",
			{ format = format, contentHash = journal.hashBytes(content), contentBytes = #content }
		)
		if entry then
			remember(entry, { content = content })
		end
		return entry, problem
	end
	function self.submission(kind: string, fields: any, attachment: any?): (any?, string?)
		local payload = table.clone(fields)
		payload.kind = kind
		local metadata = nil
		if attachment then
			if
				type(attachment.contents) ~= "string"
				or #attachment.contents ~= attachment.size
				or attachment.size <= 0
				or attachment.size > Config.fallbackLimits.attachmentMaxBytes
			then
				return nil, "That attachment could not be read safely. Choose the original file again."
			end
			metadata =
				{ name = attachment.name, size = attachment.size, contentHash = journal.hashBytes(attachment.contents) }
		end
		local entry, problem = pending.prepare("submitSupport", { fields = payload, attachment = metadata })
		if entry and attachment then
			remember(entry, { attachment = attachment })
		end
		return entry, problem
	end
	function self.supplyFile(entry: any, file: any): (boolean, string?)
		if type(file) ~= "table" or type(file.contents) ~= "string" then
			return false, "Choose the original file to resume this request."
		end
		local expected = if entry.kind == "importList" then entry.input else entry.input.attachment
		local size = if entry.kind == "importList" then expected.contentBytes else expected and expected.size
		if not expected or #file.contents ~= size or journal.hashBytes(file.contents) ~= expected.contentHash then
			return false, "This is a different file. The original request has been retained unchanged."
		end
		remember(entry, if entry.kind == "importList" then { content = file.contents } else { attachment = file })
		return true, nil
	end
	function self.forget(id: string)
		sources[id] = nil
	end
	function self.run(selected: any, progress: ((string) -> ())?): any
		local result = pending.run(selected, function(entry: any, execution: any)
			local function report(message: string)
				if progress and execution.current() then
					pcall(progress, message)
				end
			end
			local function call(method: any, ...: any): any
				if not execution.current() then
					return failure("context_changed", "The sign-in changed. Your saved request is retained.")
				end
				local result = method(...)
				if not execution.current() or not client.isResultCurrent(result) then
					return failure("context_changed", "The sign-in changed. Your saved request is retained.")
				end
				return result
			end
			local function checkpoint(patch: any): boolean
				return execution.checkpoint(patch)
			end
			local function storageFailure(): any
				return failure(
					"local_storage",
					"Studio could not save this request's progress. Keep this window open and copy its details."
				)
			end
			local status = nil
			if entry.mainAttempted then
				report("Checking the previous request")
				local checked = call(client.operationStatus, entry.id)
				if not checked.ok then
					return checked, false
				end
				status = checked.data
				local expectedKind = if entry.kind == "duplicateList"
					then "duplicateList:" .. entry.input.listId
					else entry.kind
				if status.state ~= "unknown" and status.kind ~= expectedKind then
					return failure("invalid_response", "The saved request status did not match its original operation."),
						false
				end
				if status.state == "unavailable" then
					return failure(
						"request_unavailable",
						"The earlier result is deleted or no longer accessible. It has not been recreated. Keep a copy before dismissing this request."
					),
						false
				end
				if status.state == "complete" then
					if entry.kind == "submitSupport" then
						return {
							ok = true,
							status = 200,
							data = {
								sent = true,
								submissionId = status.submissionId,
								nextAllowedAt = status.nextAllowedAt or 0,
								message = "This report was already sent. Thanks!",
							},
						},
							true
					end
					local detail = call(client.getList, status.listId)
					return detail, detail.ok
				end
				if status.state == "pending" then
					return {
						ok = true,
						status = 202,
						data = {
							sent = false,
							pending = true,
							submissionId = status.submissionId,
							message = "This delivery is awaiting confirmation. It has not been sent again.",
						},
					},
						false
				end
			end
			local source = sources[entry.id]
			if entry.kind == "importList" and not (source and source.content) then
				return failure("needs_file", "Choose the original import file to resume this saved request."), false
			end
			if entry.kind == "submitSupport" and entry.input.attachment then
				local metadata = entry.input.attachment
				local file = source and source.attachment
				local uploadId = entry.uploadId
				if not uploadId and not file then
					local savedUpload = call(client.operationStatus, entry.id .. ":upload")
					if not savedUpload.ok then
						return savedUpload, false
					end
					if savedUpload.data.uploadId then
						uploadId = savedUpload.data.uploadId
					elseif savedUpload.data.state == "unavailable" then
						return failure(
							"request_unavailable",
							"The original attachment expired or was removed. It has not been recreated."
						),
							false
					else
						return failure("needs_file", "Choose the original attachment to resume this upload."), false
					end
				end
				local upload
				if uploadId then
					local checked = call(client.getUpload, uploadId)
					if not checked.ok then
						return checked, false
					end
					upload = checked.data
				else
					report("Starting the upload")
					local started = call(client.startUpload, metadata.name, metadata.size, entry.id .. ":upload")
					if not started.ok then
						return started, false
					end
					upload, uploadId = started.data, started.data.uploadId
				end
				if not checkpoint({ uploadId = uploadId }) then
					return storageFailure(), false
				end
				if upload.expired or upload.size and upload.size ~= metadata.size then
					return failure(
						"request_unavailable",
						"The original attachment expired or its metadata changed. Your report is retained."
					),
						false
				end
				local received = upload.received or 0
				local allowedHeld = status and status.state == "retryable" and upload.status == "held"
				if upload.status and upload.status ~= "pending" and upload.status ~= "complete" and not allowedHeld then
					return failure("request_unavailable", "This attachment can no longer be submitted by this request."),
						false
				end
				if not allowedHeld and received < upload.parts and not file then
					return failure(
						"needs_file",
						"The upload is incomplete. Choose the original attachment to continue from its saved progress."
					),
						false
				end
				while not allowedHeld and received < upload.parts do
					local part = received
					local first = part * upload.chunkBytes + 1
					local encoded = Base64.encode(file.contents, first, first + upload.chunkBytes - 1)
					local sent = call(client.uploadPart, uploadId, part, encoded)
					if not sent.ok then
						-- server might've saved this part already, check before sending it again
						local checked = call(client.getUpload, uploadId)
						if not checked.ok or checked.data.received <= part then
							return sent, false
						end
						upload = checked.data
						received = upload.received
					else
						received = sent.data.received
					end
					if received <= part or received > upload.parts then
						return failure(
							"invalid_response",
							"The attachment progress was inconsistent. Its saved upload has been retained."
						),
							false
					end
					if not checkpoint({ uploadReceived = received }) then
						return storageFailure(), false
					end
					report(string.format("Uploading %d%%", math.floor(received / upload.parts * 100)))
				end
			end
			if not checkpoint({ mainAttempted = true, state = "sending" }) then
				return storageFailure(), false
			end
			if entry.kind == "createList" then
				local created = call(client.createList, entry.input.title, entry.input.template, entry.id)
				return created, created.ok
			elseif entry.kind == "duplicateList" then
				local copied = call(client.duplicateList, entry.input.listId, entry.id)
				return copied, copied.ok
			elseif entry.kind == "importList" then
				report("Importing")
				local imported = call(client.importList, entry.input.format, source.content, nil, entry.id)
				return imported, imported.ok
			elseif entry.kind == "submitSupport" then
				local payload = table.clone(entry.input.fields)
				payload.uploadId = entry.uploadId
				report(if entry.uploadId then "Checking the file and sending" else "Sending")
				local submitted = call(client.submit, payload, entry.id)
				return submitted, submitted.ok and submitted.data.sent == true
			end
			return failure("invalid_request", "This saved request type is not supported by this plugin version."), false
		end)
		if result.ok and (result.data.list or result.data.sent == true) then
			sources[selected.id] = nil
		end
		return result
	end
	function self.stop()
		table.clear(sources)
	end
	return self
end

return RequestRunner
