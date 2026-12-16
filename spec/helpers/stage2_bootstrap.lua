-- Test worker composition root: the production tasks plus the Stage 2 fixtures.
local production = require("kovelia.worker_bootstrap")
local Fixtures = require("spec.helpers.stage2_fixtures")

return function(registry, options)
    production(registry, options)
    Fixtures.register(registry)
end
