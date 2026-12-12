package app.rxlab.rxcode.state

import kotlinx.serialization.json.*

internal fun JsonObject.field(key: String) = (get(key) as? JsonPrimitive)?.contentOrNull.orEmpty()
internal fun JsonObject.records(key: String) = (get(key) as? JsonArray)?.map { it.jsonObject }.orEmpty()

/** The Mac owns local assignments and must bind a mixed group to its host key once. */
internal fun needsGroupHost(command: JsonObject): Boolean =
    command.field("cloud") != "true" || (command.field("action") == "create" &&
        command.records("members").any { it.field("cloud") != "true" })

internal class GroupSync {
    private var cache = emptyMap<String, JsonObject>()

    fun checkpoints() = buildJsonObject {
        put("checkpoints", buildJsonObject { cache.forEach { (id, group) -> put(id, group.getValue("revision")) } })
    }

    fun clear() { cache = emptyMap() }

    fun apply(response: JsonObject): List<JsonObject> {
        val authorized = response.getValue("authorized").jsonArray.map { it.jsonPrimitive.content }.toSet()
        val merged = cache.filterKeys { it in authorized }.toMutableMap()
        for (group in response.records("groups")) {
            val id = group.field("id")
            if (id in authorized) merged[id] = group
        }
        for (change in response.records("revisions")) {
            val id = change.field("id")
            if (id !in authorized) continue
            val group = merged.getValue(id)
            val checkpoint = group.field("revision").toLong()
            val revision = change.field("revision").toLong()
            if (revision <= checkpoint) continue
            check(revision == checkpoint + 1) { "Group history changed. Refreshing…" }
            val tasks = (group.records("assignments") + change.records("assignments")).associateBy { it.field("id") }
            merged[id] = JsonObject(group + change + ("assignments" to JsonArray(tasks.values.toList())))
        }
        check(merged.keys == authorized)
        cache = merged
        return cache.values.toList()
    }
}
