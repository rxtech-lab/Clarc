package app.rxlab.rxcode.state

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import org.junit.Assert.*
import org.junit.Test

class GroupSyncTest {
    private fun json(text: String) = Json.parseToJsonElement(text).jsonObject

    @Test fun cloudRequestsBypassTheMacAfterHostRegistration() {
        assertFalse(needsGroupHost(json("""{"cloud":true,"action":"send"}""")))
        assertFalse(needsGroupHost(json("""{"cloud":true,"action":"approve"}""")))
        assertFalse(needsGroupHost(json("""{"cloud":true,"action":"create","members":[{"cloud":true}]}""")))
        assertTrue(needsGroupHost(json("""{"cloud":true,"action":"create","members":[{"cloud":true},{"cloud":false}]}""")))
        assertTrue(needsGroupHost(json("""{"cloud":false,"action":"send"}""")))
    }

    @Test fun catchUpMergesOverlapsAndDropsRevokedGroups() {
        val sync = GroupSync()
        sync.apply(json("""{"authorized":["a"],"groups":[{"id":"a","revision":1,"assignments":[]}]}"""))
        val events = json("""{"authorized":["a"],"revisions":[
            {"id":"a","revision":2,"assignments":[{"id":"first","phase":"running"}]},
            {"id":"a","revision":3,"assignments":[{"id":"first","phase":"complete","reply":"Use yellow","recipient":"Alex"},
                {"id":"second","sender":"Alex","recipient":"Bea","phase":"queued"}]},
            {"id":"a","revision":4,"members":[{"id":"bea","active":false}],"assignments":[
                {"id":"second","sender":"Alex","recipient":"Bea","phase":"reassignmentRequired"}]}
        ]}""")
        sync.apply(events)
        val group = sync.apply(events).single()
        assertEquals("4", sync.checkpoints().getValue("checkpoints").jsonObject.field("a"))
        assertEquals("false", group.records("members").single().field("active"))
        val tasks = group.records("assignments")
        assertEquals(listOf("first", "second"), tasks.map { it.field("id") })
        assertEquals("Use yellow", tasks.first().field("reply"))
        assertEquals("Alex", tasks.first().field("recipient"))
        assertEquals("Alex", tasks.last().field("sender"))
        assertEquals("reassignmentRequired", tasks.last().field("phase"))
        assertTrue(sync.apply(json("""{"authorized":[],"revisions":[{"id":"a","revision":5}]}""")).isEmpty())
        assertTrue(sync.checkpoints().getValue("checkpoints").jsonObject.isEmpty())
    }

    @Test fun gapDoesNotAdvanceCheckpoint() {
        val sync = GroupSync()
        sync.apply(json("""{"authorized":["a"],"groups":[{"id":"a","revision":1}]}"""))
        assertThrows(IllegalStateException::class.java) {
            sync.apply(json("""{"authorized":["a"],"revisions":[{"id":"a","revision":3}]}"""))
        }
        assertEquals("1", sync.checkpoints().getValue("checkpoints").jsonObject.field("a"))
    }
}
