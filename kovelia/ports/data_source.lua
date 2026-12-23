-- DataSource port (ARCHITECTURE 1, 3.2): what services may ask of a site. Every method is
-- asynchronous, `method(self, params, done, opts)` (`opts.automatic` for sync) with done(value, err), because requests run in the
-- worker. Write methods are optional: a source declares them through capabilities, and a capability
-- other than "verified" means services must neither offer nor send the write.
local DataSource = {}

DataSource.REQUIRED = {
    session = {"login", "refresh"},
    catalog = {"webList", "wenkuList", "rank", "webDetail", "wenkuDetail", "exists"},
    favorites = {"folders", "list"},
    progress = {"history", "paused"},
    comments = {"list"},
}

-- capability name -> {port, method}
DataSource.WRITES = {
    favorite_write = {"favorites", "set"},
    progress_write = {"progress", "write"},
}

function DataSource.validate(ds)
    assert(type(ds) == "table", "DataSource must be a table")
    assert(type(ds.sourceId) == "function" and type(ds:sourceId()) == "string", "DataSource:sourceId() required")
    assert(type(ds.capabilities) == "function" and type(ds:capabilities()) == "table", "DataSource:capabilities() required")
    for port, methods in pairs(DataSource.REQUIRED) do
        assert(type(ds[port]) == "table", "DataSource missing port: " .. port)
        for _, m in ipairs(methods) do
            assert(type(ds[port][m]) == "function", "DataSource." .. port .. " missing " .. m)
        end
    end
    local caps = ds:capabilities()
    for cap, where in pairs(DataSource.WRITES) do
        if caps[cap] == "verified" then
            assert(type(ds[where[1]][where[2]]) == "function", "verified " .. cap .. " needs " .. where[1] .. "." .. where[2])
        end
    end
    return ds
end

function DataSource.canWrite(ds, capability)
    assert(DataSource.WRITES[capability], "unknown write capability " .. tostring(capability))
    return ds:capabilities()[capability] == "verified"
end

return DataSource
