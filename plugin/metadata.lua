-- Metadata for the self-hosted plugin archive (see README.md; not tested in a Solar2D build yet).
-- ChartScout is plain Lua: there is nothing native to link.
local metadata = {
    plugin = {
        format = "staticLibrary",
        staticLibs = {},
        frameworks = {},
        frameworksOptional = {},
    },
}

return metadata
