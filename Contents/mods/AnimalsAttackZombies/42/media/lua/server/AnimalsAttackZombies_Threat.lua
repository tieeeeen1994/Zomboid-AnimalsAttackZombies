--[[
    Animals Attack Zombies -- when an animal turns on a zombie.

    Vanilla has every animal back away from zombies. BaseAnimalBehavior.spotted() raises
    stress for a zombie within 10 tiles and runs from one within 6, unless the animal's
    definition sets fleeZombies = false, in which case zombies are ignored altogether.
    attackIfStressed only ever fires at an IsoPlayer. Nothing in vanilla starts a fight
    with a zombie.

    The roster animals have fleeZombies off (Definitions/animal/
    AnimalsAttackZombies_GeneralDefinitions.lua), and a scan here, twice a second, decides
    what each of them does instead. Real livestock are prey animals that fight only when
    they have something to defend and the odds look right, so:

      - Run, as vanilla would have made it (BaseAnimalBehavior.forceFleeFromChr, the same
        flee spotted() uses), when:
          - its species is turned off, or it is a mother without young, and a zombie is
            within FleeRange (6 tiles by default, as vanilla);
          - it is hurt, below the RetreatHealth option;
          - a crowd has gathered: CrowdLimit zombies within CrowdRadius, plus one for every
            other fighter of its kind standing with it (strength in numbers). A fight in
            progress is broken off for either of these.
      - Otherwise fight, if it has something to guard: a male guards himself and the
        animals of his kind around him; a mother guards her babies. The target is the
        zombie nearest it among those within its range of anything it guards.
        Only a zombie it has a clear straight line to counts: one on the far side of its
        pen fence or inside a house is left alone instead of being charged and given up on
        over and over. Neither is a corpse a player is dragging (a live IsoZombie while it
        is grappled).
      - Hesitation option: it does not always commit at once. Each scan it charges with a
        chance that climbs steeply as the zombie gets closer to what it guards (sure to
        charge within the last AlwaysChargePercent of its range), scaled by its species'
        temper, its aggressiveness gene and the Aggression option. Until it commits it
        stands and watches the zombie.

    The range starts at the EngageRange option and follows the animal:
      - RutRange outside the mating season for species with a rut (rams, turkey toms),
      - the breed's range percent (dairy bulls are the quickest to fight),
      - the aggressiveness gene: 0.75x at 0, 1x at the typical 0.4, 1.375x at 1
        (with GeneInfluence at 100%).

    Everything here runs on the server (or in single player), which owns the animals; a
    multiplayer client only sees the result through the animal's own sync.
]]

if isClient() then return end

require "AnimalsAttackZombies"
require "AnimalsAttackZombies_Attack" -- AAZ.clock, AAZ.engage and the given-up list
local AAZ = AnimalsAttackZombies

-- Every gameplay number is a sandbox option (AAZ.opt, defaults as in sandbox-options.txt):
--   EngageRange         tiles, before the rut, breed and gene factors
--   HerdRadius          tiles: herd mates this close to a male are his to defend, and
--                       fellow fighters this close stand with him against a crowd
--   YoungRadius         tiles: a mother defends her babies up to this far from her
--   FleeRange           tiles: roster animals that are not fighting run from a zombie this
--                       close (vanilla's BaseAnimalBehavior.spotted() uses 6)
--   CrowdLimit          zombies that make a lone fighter run; 0 turns crowds off
--   CrowdRadius         tiles: zombies this close count toward a crowd, and a hurt animal
--                       runs from one this close
--   RetreatHealth       % health below which an animal will not fight; 0 turns it off
--   RutRange            % of range outside the mating season, for species with a rut
--   ChargeChanceAtEdge  % chance per scan to commit to a zombie at the edge of the range,
--   ChargeChanceUpClose % and right beside what it guards, rising with closeness squared
--   AlwaysChargePercent % of the range, from what it guards, inside which it always commits
--   Aggression          multiplier on the chance to commit
-- These stay fixed: they fit the engine or mirror vanilla, not the game's balance.
local SCAN_INTERVAL = 0.5    -- animation seconds between scans
local SCAN_MIN_REAL_MS = 100 -- and at least this much real time, so fast forward does not scan every frame
local FLEE_INTERVAL = 4      -- vanilla waits timerFleeAgain (200 ticks, about 4 s) before running again

local nextScan = 0
local lastScanMs = 0
local lastFlee = {} -- IsoAnimal -> AAZ.clock when it last ran

local function isActive(animal)
    return animal ~= nil and not animal:isDead() and animal:getCurrentSquare() ~= nil
        and animal:getVehicle() == nil and not animal:isOnHook() and not animal:isHeld()
end

local function getEngageRange(animal, profile)
    local range = AAZ.opt("EngageRange", 6)
    if profile.rut and not animal:isInMatingSeason() then
        range = range * AAZ.opt("RutRange", 50) / 100
    end
    local breed = animal:getBreed()
    local percent = breed and AAZ.breedRange(profile, string.lower(breed:getName()))
    if percent then
        range = range * percent / 100
    end
    range = range * (0.75 + AAZ.getGene(animal, "aggressiveness", 0.4) * 0.625)
    return math.max(1, range)
end

local function isHurt(animal)
    local threshold = AAZ.opt("RetreatHealth", 40)
    return threshold > 0 and animal:getHealth() * 100 < threshold
end

-- Cost (2026-11-29, from the server profile in a coop of ~1200 chickens: 456 ms a scan, half
-- the server's time). The first version read every loaded animal through the Java API before
-- looking for a zombie, walked cell:getAnimals() (a new LinkedList each call, so get(i)
-- starts from the head every time) by index, gave every rooster a guard point table per
-- chicken within HerdRadius, and compared every fighter with every other. Now the zombies
-- come first (no zombie, no work), an animal farther than `reach` from every zombie is
-- dropped after reading its position, a herd mate is a guard point only while a zombie is
-- within the animal's engage range of it, and "near" lookups go through buckets. The
-- outcome is the same: an animal beyond reach could not have found a target, a crowd or
-- anything to run from, and a guard point with no zombie in range anchors nothing. Kahlua
-- tables are Java HashMaps with double keys, which get slow as long array-like tables, so
-- buckets also keep the lists short.

-- Buckets of things by floor and square of `size` tiles.
local function newGrid(size)
    return { size = size }
end

local function bucketKey(cx, cy, z)
    return (z + 64) * 1e10 + (cx + 50000) * 1e5 + cy
end

local function gridAdd(grid, item)
    local size = grid.size
    local key = bucketKey(math.floor(item.x / size), math.floor(item.y / size), item.z)
    local bucket = grid[key]
    if not bucket then
        bucket = { n = 0 }
        grid[key] = bucket
    end
    bucket.n = bucket.n + 1
    bucket[bucket.n] = item
end

-- The buckets that cover the square of radius r around x, y on floor z.
local function gridBuckets(grid, x, y, z, r)
    local size, found = grid.size, { n = 0 }
    for cx = math.floor((x - r) / size), math.floor((x + r) / size) do
        for cy = math.floor((y - r) / size), math.floor((y + r) / size) do
            local bucket = grid[bucketKey(cx, cy, z)]
            if bucket then
                found.n = found.n + 1
                found[found.n] = bucket
            end
        end
    end
    return found
end

-- Squared distance from x, y to the nearest zombie on floor z within r, or nil.
local function nearestZombieD2(zombieGrid, x, y, z, r)
    local best, r2 = nil, r * r
    local buckets = gridBuckets(zombieGrid, x, y, z, r)
    for b = 1, buckets.n do
        local bucket = buckets[b]
        for i = 1, bucket.n do
            local zd = bucket[i]
            local dx, dy = zd.x - x, zd.y - y
            local d2 = dx * dx + dy * dy
            if d2 <= r2 and (not best or d2 < best) then
                best = d2
            end
        end
    end
    return best
end

-- The widest engage range any roster animal can have with the current options (the largest
-- of each of getEngageRange's factors), and how far from a zombie an animal still matters.
local function getReach()
    local engage = AAZ.opt("EngageRange", 6) * math.max(1, AAZ.opt("RutRange", 50) / 100)
    local breedMax = 100
    for _, profile in pairs(AAZ.roster) do
        for breed in pairs(profile.breeds or {}) do
            breedMax = math.max(breedMax, AAZ.breedRange(profile, breed) or 0)
        end
    end
    local geneMax = math.max(0, 0.4 + 0.6 * AAZ.opt("GeneInfluence", 100) / 100)
    local rangeMax = math.max(1, engage * breedMax / 100 * (0.75 + geneMax * 0.625))
    local herdRadius, crowdRadius = AAZ.opt("HerdRadius", 8), AAZ.opt("CrowdRadius", 8)
    local reach = math.max(rangeMax + math.max(herdRadius, AAZ.opt("YoungRadius", 15)),
        crowdRadius + herdRadius, AAZ.opt("FleeRange", 6))
    return rangeMax, reach
end

local function collectZombies(cell, reach)
    local grid, count = newGrid(math.max(8, reach)), 0
    local list = cell:getZombieList()
    for i = 0, list:size() - 1 do
        local zombie = list:get(i)
        if AAZ.isFightableZombie(zombie) then
            count = count + 1
            gridAdd(grid, { zombie = zombie, x = zombie:getX(), y = zombie:getY(), z = math.floor(zombie:getZ()) })
        end
    end
    return count, grid
end

-- herds: group -> the animals of that group with a zombie within rangeMax (guard points).
-- roster: the roster animals within reach of a zombie, or fighting, with their profile when
-- their species is turned on.
local function collectAnimals(cell, zombieGrid, rangeMax, reach)
    local herds, roster, rosterCount = {}, {}, 0
    local rangeMax2 = rangeMax * rangeMax
    local it = cell:getAnimals():iterator()
    while it:hasNext() do
        local animal = it:next()
        local x, y, z = animal:getX(), animal:getY(), math.floor(animal:getZ())
        local zd2 = nearestZombieD2(zombieGrid, x, y, z, reach)
        if (zd2 or AAZ.isEngaged(animal)) and isActive(animal) then
            local animalType = animal:getAnimalType()
            local def = AnimalDefinitions.animals[animalType]
            if def and def.group and zd2 and zd2 <= rangeMax2 then
                local herd = herds[def.group]
                if not herd then
                    herd = { n = 0 }
                    herds[def.group] = herd
                end
                herd.n = herd.n + 1
                herd[herd.n] = { animal = animal, x = x, y = y, z = z, zd2 = zd2 }
            end
            if AAZ.roster[animalType] then
                rosterCount = rosterCount + 1
                roster[rosterCount] = {
                    animal = animal, x = x, y = y, z = z,
                    group = def and def.group,
                    profile = AAZ.getProfile(animal),
                }
            end
        end
    end
    return herds, roster
end

-- The spots this animal defends that a zombie within its range could threaten, or nil when
-- it has nothing to defend. Its own spot is always one.
local function getGuardPoints(entry, herds, range)
    local points = { entry }
    local youngRadius, herdRadius = AAZ.opt("YoungRadius", 15), AAZ.opt("HerdRadius", 8)
    if entry.profile.guards == "young" then
        local babies = entry.animal:getBabies()
        local any = false
        if babies then
            for i = 0, babies:size() - 1 do
                local baby = babies:get(i)
                if isActive(baby) and baby:isBaby() and math.floor(baby:getZ()) == entry.z then
                    local bx, by = baby:getX(), baby:getY()
                    local dx, dy = bx - entry.x, by - entry.y
                    if dx * dx + dy * dy <= youngRadius * youngRadius then
                        any = true
                        points[#points + 1] = { x = bx, y = by }
                    end
                end
            end
        end
        if not any then
            return nil
        end
    else
        local herd = herds[entry.group]
        local r2, range2 = herdRadius * herdRadius, range * range
        for i = 1, herd and herd.n or 0 do
            local mate = herd[i]
            if mate.zd2 <= range2 and mate.animal ~= entry.animal and mate.z == entry.z then
                local dx, dy = mate.x - entry.x, mate.y - entry.y
                if dx * dx + dy * dy <= r2 then
                    points[#points + 1] = mate
                end
            end
        end
    end
    return points
end

-- The zombie nearest the animal among those within range of any spot it guards and in a
-- clear straight line from it, the spot nearest that zombie, and how far the zombie is
-- from it.
local function pickTarget(entry, points, range, zombieGrid)
    local minX, maxX, minY, maxY = entry.x, entry.x, entry.y, entry.y
    for _, p in ipairs(points) do
        minX, maxX = math.min(minX, p.x), math.max(maxX, p.x)
        minY, maxY = math.min(minY, p.y), math.max(maxY, p.y)
    end
    minX, maxX, minY, maxY = minX - range, maxX + range, minY - range, maxY + range

    local r2 = range * range
    local candidates = {}
    local cx, cy = (minX + maxX) / 2, (minY + maxY) / 2
    local buckets = gridBuckets(zombieGrid, cx, cy, entry.z, math.max(maxX - cx, maxY - cy))
    for b = 1, buckets.n do
        local bucket = buckets[b]
        for i = 1, bucket.n do
            local z = bucket[i]
            if z.x >= minX and z.x <= maxX and z.y >= minY and z.y <= maxY
                    and not AAZ.isGivenUp(entry.animal, z.zombie) then
                local anchor, anchorD2
                for _, p in ipairs(points) do
                    local dx, dy = z.x - p.x, z.y - p.y
                    local pd2 = dx * dx + dy * dy
                    if pd2 <= r2 and (not anchorD2 or pd2 < anchorD2) then
                        anchor, anchorD2 = p, pd2
                    end
                end
                if anchor then
                    local dx, dy = z.x - entry.x, z.y - entry.y
                    candidates[#candidates + 1] = { z = z, anchor = anchor, anchorD2 = anchorD2, d2 = dx * dx + dy * dy }
                end
            end
        end
    end
    -- Nearest first, and the line walk only until one is clear.
    table.sort(candidates, function(a, b) return a.d2 < b.d2 end)
    for _, c in ipairs(candidates) do
        if AAZ.hasClearLine(entry.animal, c.z.zombie) then
            return c.z, c.anchor, math.sqrt(c.anchorD2)
        end
    end
    return nil
end

-- Whether the animal commits to a charge this scan (Hesitation option).
local function commits(animal, profile, anchorDist, range)
    if not AAZ.opt("Hesitation", true) then
        return true
    end
    local closeness = 1 - anchorDist / range
    if closeness >= 1 - AAZ.opt("AlwaysChargePercent", 15) / 100 then
        return true
    end
    local edge = AAZ.opt("ChargeChanceAtEdge", 4) / 100
    local close = AAZ.opt("ChargeChanceUpClose", 60) / 100
    local chance = (edge + (close - edge) * closeness * closeness)
        * AAZ.tuning(profile, "Temper")
        * (0.5 + AAZ.getGene(animal, "aggressiveness", 0.4))
        * AAZ.opt("Aggression", 1)
    return ZombRandFloat(0, 1) < chance
end

-- How many things in the grid are within radius of the entry (and accepted, when given).
local function countNear(grid, entry, radius, accept)
    local count, r2 = 0, radius * radius
    local buckets = gridBuckets(grid, entry.x, entry.y, entry.z, radius)
    for b = 1, buckets.n do
        local bucket = buckets[b]
        for i = 1, bucket.n do
            local other = bucket[i]
            local dx, dy = other.x - entry.x, other.y - entry.y
            if dx * dx + dy * dy <= r2 and (not accept or accept(entry, other)) then
                count = count + 1
            end
        end
    end
    return count
end

-- Another fighter of the same kind, standing with this one.
local function isAlly(entry, other)
    return other ~= entry and other.group == entry.group
end

local function isOutnumbered(entry, zombieGrid, fighterGrid)
    local limit = AAZ.opt("CrowdLimit", 4)
    if limit <= 0 then
        return false
    end
    return countNear(zombieGrid, entry, AAZ.opt("CrowdRadius", 8))
        >= limit + countNear(fighterGrid, entry, AAZ.opt("HerdRadius", 8), isAlly)
end

local function runFromZombies(entry, zombieGrid, radius)
    local animal = entry.animal
    if animal:isAnimalMoving() then
        return
    end
    local last = lastFlee[animal]
    if last and AAZ.clock - last < FLEE_INTERVAL then
        return
    end

    local nearest, nearestD2
    local buckets = gridBuckets(zombieGrid, entry.x, entry.y, entry.z, radius)
    for b = 1, buckets.n do
        local bucket = buckets[b]
        for i = 1, bucket.n do
            local z = bucket[i]
            local dx, dy = z.x - entry.x, z.y - entry.y
            local d2 = dx * dx + dy * dy
            if d2 <= radius * radius and (not nearestD2 or d2 < nearestD2) then
                nearest, nearestD2 = z, d2
            end
        end
    end
    if nearest then
        animal:getBehavior():forceFleeFromChr(nearest.zombie)
        lastFlee[animal] = AAZ.clock
    end
end

local function pruneLastFlee()
    local stale = {}
    for animal, time in pairs(lastFlee) do
        if AAZ.clock - time >= FLEE_INTERVAL then
            stale[#stale + 1] = animal
        end
    end
    for _, animal in ipairs(stale) do
        lastFlee[animal] = nil
    end
end

-- A hesitating animal stands and watches the zombie it is sizing up.
local function watch(animal, zombie)
    if not animal:isAnimalMoving() then
        animal:faceThisObject(zombie)
    end
end

local function scan()
    local cell = getCell()
    if not cell then
        return
    end
    pruneLastFlee()
    AAZ.pruneGivenUp()

    local rangeMax, reach = getReach()
    local zombieCount, zombieGrid = collectZombies(cell, reach)
    if zombieCount == 0 then
        return
    end
    local herds, roster = collectAnimals(cell, zombieGrid, rangeMax, reach)
    if #roster == 0 then
        return
    end

    -- Sort the roster into fighters and runners first: the crowd check needs to know who
    -- stands with whom.
    local fighters, runners = {}, {}
    local fighterGrid = newGrid(math.max(4, AAZ.opt("HerdRadius", 8)))
    for _, entry in ipairs(roster) do
        if entry.profile and not isHurt(entry.animal) then
            entry.range = getEngageRange(entry.animal, entry.profile)
            entry.points = getGuardPoints(entry, herds, entry.range)
        end
        if entry.points then
            fighters[#fighters + 1] = entry
            gridAdd(fighterGrid, entry)
        else
            -- Hurt, its young gone or its species turned off: a fight in progress ends too.
            AAZ.disengage(entry.animal)
            if isHurt(entry.animal) then
                entry.fleeRadius = AAZ.opt("CrowdRadius", 8)
            else
                entry.fleeRadius = AAZ.opt("FleeRange", 6)
            end
            runners[#runners + 1] = entry
        end
    end

    for _, entry in ipairs(fighters) do
        if isOutnumbered(entry, zombieGrid, fighterGrid) then
            AAZ.disengage(entry.animal)
            runFromZombies(entry, zombieGrid, AAZ.opt("CrowdRadius", 8))
        elseif not AAZ.isEngaged(entry.animal) then
            local target, anchor, anchorDist = pickTarget(entry, entry.points, entry.range, zombieGrid)
            if target then
                if commits(entry.animal, entry.profile, anchorDist, entry.range) then
                    AAZ.engage(entry.animal, target.zombie, entry.profile, entry.range, anchor.x, anchor.y)
                else
                    watch(entry.animal, target.zombie)
                end
            end
        end
    end

    for _, entry in ipairs(runners) do
        runFromZombies(entry, zombieGrid, entry.fleeRadius)
    end
end

local function onTick()
    if AAZ.clock < nextScan then
        return
    end
    local now = getTimestampMs()
    if now - lastScanMs < SCAN_MIN_REAL_MS then
        return
    end
    nextScan = AAZ.clock + SCAN_INTERVAL
    lastScanMs = now
    scan()
end

Events.OnTick.Add(onTick)
