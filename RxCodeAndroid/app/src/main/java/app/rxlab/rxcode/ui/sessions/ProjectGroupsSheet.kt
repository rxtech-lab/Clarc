package app.rxlab.rxcode.ui.sessions

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import app.rxlab.rxcode.state.MobileAppState
import app.rxlab.rxcode.state.MobileState
import app.rxlab.rxcode.ui.util.HapticEvent
import app.rxlab.rxcode.ui.util.RxMarkdownText
import app.rxlab.rxcode.ui.util.rememberHaptics
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.serialization.json.*

private fun JsonObject.value(key: String) = (get(key) as? JsonPrimitive)?.contentOrNull.orEmpty()
private fun JsonObject.rows(key: String) = (get(key) as? JsonArray)?.map { it.jsonObject }.orEmpty()
private fun newId() = UUID.randomUUID().toString().uppercase()

internal fun groupMention(draft: String): String? {
    val at = draft.lastIndexOf('@')
    if (at < 0 || (at > 0 && !draft[at - 1].isWhitespace())) return null
    val prefix = draft.take(at)
    val line = prefix.substringAfterLast('\n')
    if (line.trimStart().startsWith(">") || line.startsWith("    ") || line.startsWith("\t") ||
        listOf('"', '\'', '\u0060', '“', '‘').any { ch -> line.count { it == ch } % 2 == 1 } ||
        listOf("~~~", "\u0060\u0060\u0060").any { prefix.split(it).size % 2 == 0 }) return null
    return draft.drop(at + 1).takeUnless { it.contains('\n') }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ProjectGroupsSheet(state: MobileState, initialProject: UUID, model: MobileAppState, close: () -> Unit) {
    var project by remember { mutableStateOf(initialProject) }
    var directory by remember { mutableStateOf(JsonObject(emptyMap())) }
    val flowcy = model.flowcyGroups
    val signedIn by flowcy.signedIn.collectAsState()
    val authError by flowcy.error.collectAsState()
    var remote by remember(signedIn) { mutableStateOf(JsonObject(emptyMap())) }
    var creating by remember { mutableStateOf(false) }
    var groupId by remember { mutableStateOf("") }
    var newGroupId by remember { mutableStateOf(newId()) }
    var title by remember { mutableStateOf("") }
    var chosen by remember { mutableStateOf(listOf<String>()) }
    var default by remember { mutableStateOf("") }
    var draft by remember(groupId) { mutableStateOf("") }
    var recipient by remember(groupId) { mutableStateOf("") }
    var messageId by remember(groupId) { mutableStateOf(newId()) }
    var pending by remember(groupId) { mutableStateOf<JsonObject?>(null) }
    var notes by remember(groupId) { mutableStateOf<String?>(null) }
    var error by remember { mutableStateOf("") }
    var busy by remember { mutableStateOf(false) }
    var refresh by remember { mutableIntStateOf(0) }
    val haptics = rememberHaptics()
    val scope = rememberCoroutineScope()
    val groups = directory.rows("groups").filter { it.value("cloud") == "false" } + remote.rows("groups")
    val agents = directory.rows("members").filter { it.value("cloud") == "false" } + remote.rows("members")
    val group = groups.firstOrNull { it.value("id") == groupId }

    LaunchedEffect(flowcy) { flowcy.restore() }
    LaunchedEffect(authError) { authError?.let { error = it; flowcy.error.value = null } }
    LaunchedEffect(refresh, signedIn) {
        var reported = false
        while (signedIn) {
            try {
                remote = flowcy.directory()
                reported = false
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) {
                if (!reported && error.isEmpty()) {
                    error = e.message.orEmpty()
                    reported = true
                }
                remote = JsonObject(emptyMap())
            }
            delay(3500)
        }
    }
    LaunchedEffect(refresh, state.activeDesktopPubkey) {
        while (state.activeDesktopPubkey.isNotBlank()) {
            try {
                directory = model.groupRequest()
            } catch (e: CancellationException) { throw e }
            catch (e: Exception) {
                directory = JsonObject(emptyMap())
            }
            delay(3500)
        }
    }

    fun submit(command: JsonObject) {
        if (busy) return
        busy = true
        scope.launch {
            try {
                model.groupRequest(command)
                groupId = command.value("groupID")
                creating = false
                newGroupId = newId()
                chosen = emptyList()
                default = ""
                title = ""
                if (command.value("action") == "send") {
                    draft = ""
                    messageId = newId()
                    recipient = ""
                }
                if (command.value("action") == "note") notes = null
                refresh++
                haptics.play(HapticEvent.LightTap)
            } catch (e: Exception) {
                error = e.message.orEmpty()
            } finally {
                busy = false
            }
        }
    }

    fun action(name: String, assignment: JsonObject? = null, target: String? = null) = buildJsonObject {
        put("action", name)
        put("id", newId())
        put("groupID", groupId)
        put("cloud", group?.value("cloud") == "true")
        put("text", if (name == "note") notes.orEmpty() else "")
        if (assignment != null) put("attemptID", assignment.value("attemptID"))
        if (target != null) put("recipientID", target)
    }

    ModalBottomSheet(onDismissRequest = close, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
        Box(Modifier.fillMaxSize()) {
            Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(18.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (groupId.isEmpty()) {
                    TextButton(enabled = !busy, onClick = {
                        if (signedIn) pending = buildJsonObject { put("action", "logout") }
                        else scope.launch {
                            try { flowcy.signIn() } catch (_: Exception) { error = "Could not start Flowcy sign-in." }
                        }
                        haptics.play(HapticEvent.LightTap)
                    }) { Text(if (signedIn) "Sign out of Flowcy" else "Sign in to Flowcy") }
                }
                if (creating || groupId.isNotEmpty()) {
                    TextButton(onClick = { creating = false; groupId = "" }) { Text("Back to groups") }
                }
                if (creating) {
                    Text("New Group", style = MaterialTheme.typography.titleLarge)
                    var expanded by remember { mutableStateOf(false) }
                    Box {
                        TextButton(onClick = { expanded = true }) {
                            Text("Project · " + state.projects.firstOrNull { it.id == project }?.name.orEmpty())
                        }
                        DropdownMenu(expanded, { expanded = false }) {
                            state.projects.forEach { p ->
                                DropdownMenuItem(text = { Text(p.name) }, onClick = { project = p.id; expanded = false })
                            }
                        }
                    }
                    OutlinedTextField(title, { title = it }, label = { Text("Group name") })
                    Text("Select members and a default agent")
                    agents.forEach { agent ->
                        val id = agent.value("id")
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Checkbox(id in chosen, { selected ->
                                chosen = if (selected) chosen + id else chosen - id
                                if (default !in chosen) default = chosen.firstOrNull().orEmpty()
                                haptics.play(HapticEvent.Selection)
                            })
                            Text(agent.value("name") + if (agent.value("cloud") == "true") " · Flowcy" else " · Local")
                            if (id in chosen) RadioButton(id == default, { default = id })
                        }
                    }
                    val members = agents.filter { it.value("id") in chosen }
                    val cloud = members.any { it.value("cloud") == "true" }
                    if (cloud) Text("Flowcy can access the group transcript, shared notes and files sent to the group.")
                    Button(enabled = !busy && members.isNotEmpty() && title.isNotBlank(), onClick = {
                        submit(buildJsonObject {
                            put("action", "create"); put("id", newGroupId); put("groupID", newGroupId)
                            put("text", title); put("projectID", project.toString().uppercase())
                            put("members", JsonArray(members)); put("recipientID", default); put("cloud", cloud)
                        })
                    }) { Text("Create") }
                } else if (groupId.isEmpty()) {
                    Button(onClick = { creating = true }) { Text("New Group") }
                    groups.filter { it.value("projectID").equals(project.toString(), true) }.forEach { row ->
                        TextButton(onClick = { groupId = row.value("id") }) { Text(row.value("title")) }
                    }
                } else if (group != null) {
                    Text(group.value("title"), style = MaterialTheme.typography.titleLarge)
                    if (group.value("notes").isNotBlank()) RxMarkdownText(group.value("notes"))
                    TextButton(onClick = { notes = group.value("notes") }) { Text("Edit shared notes") }
                    val active = group.rows("members").filter { it.value("active") == "true" }
                    group.rows("assignments").forEach {
                        val phase = when (val value = it.value("phase")) {
                            "awaitingApproval" -> "Awaiting approval"
                            "waitingForHost" -> "Waiting for host"
                            "reassignmentRequired" -> "Reassignment required"
                            "unconfirmedStart" -> "Unconfirmed start"
                            else -> value.replaceFirstChar { letter -> letter.uppercase() }
                        }
                        Text(it.value("sender") + " → " + it.value("recipient") + " · " + phase)
                        RxMarkdownText(it.value("text"))
                        if (it.value("reply").isNotBlank()) {
                            Text(it.value("recipient"), style = MaterialTheme.typography.titleSmall)
                            RxMarkdownText(it.value("reply"))
                        }
                        val approval = it["approval"] as? JsonObject
                        if (approval != null && it.value("phase") == "awaitingApproval") {
                            val proposal = approval.getValue("handoff").jsonObject
                            Text("Handoff to " + active.firstOrNull { m -> m.value("id") == proposal.value("recipientID") }?.value("name").orEmpty())
                            RxMarkdownText(proposal.value("text"))
                            val assignment = it
                            Row {
                                for (decision in listOf("approve", "deny")) {
                                    TextButton(onClick = {
                                        submit(JsonObject(action(decision, assignment) + ("approvalID" to JsonPrimitive(approval.value("id")))))
                                    }) { Text(if (decision == "approve") "Approve" else "Decline") }
                                }
                            }
                        }
                        when (it.value("phase")) {
                            "failed", "unconfirmedStart" -> Row {
                                TextButton(onClick = { pending = action("retry", it) }) { Text("Retry") }
                                if (it.value("phase") == "unconfirmedStart") {
                                    TextButton(onClick = { pending = action("resolve", it) }) { Text("End attempt") }
                                }
                            }
                            "reassignmentRequired" -> {
                                var expanded by remember { mutableStateOf(false) }
                                Box {
                                    TextButton(onClick = { expanded = true }) { Text("Reassign") }
                                    DropdownMenu(expanded, { expanded = false }) {
                                        active.forEach { member ->
                                            DropdownMenuItem(text = { Text(member.value("name")) }, onClick = {
                                                expanded = false
                                                submit(action("reassign", it, member.value("id")))
                                            })
                                        }
                                    }
                                }
                            }
                        }
                    }
                    val target = recipient.ifEmpty { group.value("defaultID") }
                    TextButton(onClick = { recipient = "" }) {
                        Text("To " + active.firstOrNull { it.value("id") == target }?.value("name").orEmpty())
                    }
                    groupMention(draft)?.let { query ->
                        active.filter { it.value("name").contains(query, true) }.forEach { member ->
                            TextButton(onClick = {
                                recipient = member.value("id")
                                draft = draft.substringBeforeLast('@')
                                haptics.play(HapticEvent.Selection)
                            }) { Text("@" + member.value("name")) }
                        }
                    }
                    OutlinedTextField(draft, { draft = it }, enabled = !busy, label = { Text("Assign with @") })
                    Button(enabled = !busy && draft.isNotBlank() && active.any { it.value("id") == target }, onClick = {
                        submit(buildJsonObject {
                            put("action", "send"); put("id", messageId); put("groupID", groupId)
                            put("text", draft); put("recipientID", target); put("cloud", group.value("cloud") == "true")
                        })
                    }) { Text("Send") }
                } else Text("Group unavailable")
            }
            if (busy) CircularProgressIndicator(Modifier.align(Alignment.Center))
        }
    }
    if (group != null && notes != null) {
        ModalBottomSheet(onDismissRequest = { if (!busy) notes = null }) {
            Box(Modifier.fillMaxSize()) {
                Column(Modifier.fillMaxSize().padding(16.dp)) {
                    Text("Shared notes", style = MaterialTheme.typography.titleLarge)
                    OutlinedTextField(notes.orEmpty(), { notes = it }, Modifier.fillMaxWidth().weight(1f), enabled = !busy)
                    Button(onClick = { submit(action("note")) }, enabled = !busy) { Text("Save") }
                }
                if (busy) CircularProgressIndicator(Modifier.align(Alignment.Center))
            }
        }
    }
    if (pending?.value("action") == "logout") AlertDialog(onDismissRequest = { pending = null },
        text = { Text("Sign out of Flowcy on this device?") },
        dismissButton = { TextButton(onClick = { pending = null }) { Text("Cancel") } },
        confirmButton = { TextButton(onClick = {
            pending = null
            scope.launch { flowcy.signOut(); chosen = emptyList(); default = "" }
        }) { Text("Sign out") } })
    pending?.takeIf { group != null && it.value("action") != "logout" }?.let { command ->
        AlertDialog(onDismissRequest = { pending = null },
            text = { Text("Earlier work may have started. Check for side effects before continuing.") },
            dismissButton = { TextButton(onClick = { pending = null }) { Text("Cancel") } },
            confirmButton = {
                TextButton(onClick = { pending = null; submit(command) }) {
                    Text(if (command.value("action") == "retry") "Retry with a new attempt" else "End attempt")
                }
            })
    }
    if (error.isNotEmpty()) AlertDialog(onDismissRequest = { error = "" }, text = { Text(error) },
        confirmButton = { TextButton(onClick = { error = "" }) { Text("OK") } })
}
