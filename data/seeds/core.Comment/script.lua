-- core.Comment lifecycle hooks.
--
-- The `author` field is the comment's ownership anchor: the `mine` named
-- scope (author: $self) drives author-scoped read/update/delete grants. The
-- create hook forces it to the caller's account id so a caller can never
-- spoof authorship. System-context creates (seeding, sweeps) leave it null.
--
-- A bare actor id is stored; the post-hook Normalize pass qualifies it to
-- the canonical `iam.Account.<id>` reference form.
--
-- Thread rules live here too:
--   * `reply_to` is settable only at create time and must reference a live
--     comment attached to the same target document. Threads nest to any
--     depth; the panel caps the visual indent, the data does not.
--     Existence itself is already gated by the reference existence check;
--     the hook adds the same-target rule on top, so a reply can never
--     cross from one host document to another.
--   * `edited_at` is stamped by the update hook when the body actually
--     changes. It is read_only in the definition, so callers can never set
--     it directly.
--
-- Mentions are not handled here. `Document::Mention` notifies the accounts
-- named by an `urn:facet:iam.Account.<id>` URN in any longtext field of any
-- doctype, driven by the write pipeline — see doc/backend/notifications.md.

local export = {}

-- Reference values arrive normalized to the qualified storage form
-- (`core.Comment.<id>`); `document.get` expects the bare opaque id.
local function bare_comment_id(ref)
    if type(ref) ~= "string" then return nil end
    return ref:gsub("^core%.Comment%.", "")
end

local function fetch_comment_content(id)
    if id == nil then return nil end
    local ok, proj = pcall(document.get, "Comment", id)
    if not ok then return nil end
    return util.json_decode(proj.content)
end

function export.create(ctx)
    local reply_to = ctx.root["reply_to"]
    if reply_to ~= nil then
        local parent = fetch_comment_content(bare_comment_id(reply_to))
        if parent == nil then
            ctx.error("reply_to must reference an existing comment")
            return
        end
        if parent["target"] ~= ctx.root["target"] then
            ctx.error("reply_to must reference a comment attached to the same resource")
            return
        end
    end

    if ctx.actor == nil or ctx.actor.system then return end

    local supplied = ctx.root["author"]
    if supplied ~= nil and supplied ~= ctx.actor.id then
        ctx.error("Cannot create a comment authored by another account. author must be omitted.")
        return
    end
    ctx.root.author = ctx.actor.id
end

function export.update(ctx)
    -- The pre-persist projection still holds the old content on the same
    -- transaction connection, so it is the immutability baseline.
    local old = fetch_comment_content(ctx.doc_id)
    local old_reply_to = old ~= nil and old["reply_to"] or nil
    local new_reply_to = ctx.root["reply_to"]

    if ctx.patch["reply_to"] ~= nil then
        if new_reply_to ~= old_reply_to then
            ctx.error("reply_to cannot be changed after the comment is created")
            return
        end
    elseif old_reply_to ~= nil and new_reply_to == nil then
        -- An explicit null in the patch is stripped from the Lua view of
        -- both the patch and the merged content, so a cleared value shows
        -- up as an absent key over a non-null old value.
        ctx.error("reply_to cannot be cleared after the comment is created")
        return
    end

    -- Stamp the edit marker only on a real body change; a PATCH that
    -- resubmits the same body stays a no-op.
    local new_body = ctx.patch["body"]
    local body_changed = new_body ~= nil and (old == nil or new_body ~= old["body"])
    if body_changed then
        ctx.root["edited_at"] = ctx.now
    end
end

return export
