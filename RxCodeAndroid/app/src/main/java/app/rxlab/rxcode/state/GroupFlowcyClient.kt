package app.rxlab.rxcode.state

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.util.Base64
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import java.security.MessageDigest
import java.security.SecureRandom
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.*
import okhttp3.FormBody
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody

/** RxCode public OAuth client with PKCE. Account credentials never cross the paired link. */
internal class GroupFlowcyClient(private val context: Context) {
    private val issuer = "https://auth.rxlab.app/api/oauth/"
    private val clientID = "client_c54bc9da3f244da5be35588e94f20f5e"
    private val redirect = "rxcode://oauth-callback"
    private val base = "https://www.flowcy.dev/api/v1/agent/cloud/"
    private val groups = "conversations/projects"
    private val http = OkHttpClient.Builder().followRedirects(false).build()
    private val mutex = Mutex()
    private val sync = GroupSync()
    private val prefs by lazy {
        val key = MasterKey.Builder(context).setKeyScheme(MasterKey.KeyScheme.AES256_GCM).build()
        EncryptedSharedPreferences.create(context, "flowcy_groups", key,
            EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
            EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM)
    }
    val signedIn = MutableStateFlow(false)
    val error = MutableStateFlow<String?>(null)

    private fun encode(bytes: ByteArray) = Base64.encodeToString(bytes, Base64.NO_WRAP or Base64.NO_PADDING or Base64.URL_SAFE)
    private fun nonce() = encode(ByteArray(32).also { SecureRandom().nextBytes(it) })

    suspend fun restore() = withContext(Dispatchers.IO) {
        mutex.withLock { signedIn.value = prefs.contains("access") }
    }

    suspend fun signIn() = withContext(Dispatchers.IO) {
        val state = nonce()
        val verifier = nonce()
        prefs.edit().putString("state", state).putString("verifier", verifier)
            .putLong("started", System.currentTimeMillis()).commit()
        val url = (issuer + "authorize").toHttpUrl().newBuilder()
            .addQueryParameter("client_id", clientID).addQueryParameter("redirect_uri", redirect)
            .addQueryParameter("code_challenge_method", "S256").addQueryParameter("response_type", "code")
            .addQueryParameter("code_challenge", encode(MessageDigest.getInstance("SHA-256").digest(verifier.toByteArray())))
            .addQueryParameter("scope", "openid read:profile read:email").addQueryParameter("state", state).build()
        context.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url.toString())).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
    }

    suspend fun finishSignIn(uri: Uri) = withContext(Dispatchers.IO) {
        mutex.withLock {
            if (uri.scheme != "rxcode" || uri.host != "oauth-callback" || !uri.path.isNullOrEmpty()) return@withLock
            val state = prefs.getString("state", null) ?: return@withLock
            if (state != uri.getQueryParameter("state")) return@withLock
            val verifier = prefs.getString("verifier", null) ?: return@withLock
            prefs.edit().remove("state").remove("verifier").commit()
            val code = uri.getQueryParameter("code")
            if (code == null || System.currentTimeMillis() - prefs.getLong("started", 0) !in 0L..600000L) {
                error.value = "Flowcy sign-in expired or was cancelled."
                return@withLock
            }
            try {
                exchange(FormBody.Builder().add("grant_type", "authorization_code").add("code", code)
                    .add("redirect_uri", redirect).add("code_verifier", verifier), false)
                sync.clear()
                signedIn.value = true
            } catch (_: Exception) { error.value = "Could not sign in to Flowcy." }
        }
    }

    private fun clearAccount() {
        sync.clear()
        prefs.edit().clear().commit()
        signedIn.value = false
    }

    suspend fun signOut() = withContext(Dispatchers.IO) { mutex.withLock { clearAccount() } }

    private fun exchange(body: FormBody.Builder, refreshing: Boolean) {
        val request = Request.Builder().url(issuer + "token").post(body.add("client_id", clientID).build()).build()
        http.newCall(request).execute().use { response ->
            if (refreshing && response.code in listOf(400, 401, 403)) clearAccount()
            check(response.isSuccessful) { "Renew your Flowcy sign-in." }
            val tokens = Json.parseToJsonElement(response.body!!.string()).jsonObject
            val access = tokens.field("access_token")
            check(access.isNotBlank())
            val edit = prefs.edit().putString("access", access)
            if (!refreshing) edit.remove("refresh")
            tokens.field("refresh_token").takeIf { it.isNotBlank() }?.let { edit.putString("refresh", it) }
            check(edit.commit())
        }
    }

    private fun request(path: String, body: JsonObject? = null, refresh: Boolean = true): JsonObject {
        val access = prefs.getString("access", null) ?: error("Sign in to Flowcy.")
        val builder = Request.Builder().url(base + path).header("Authorization", "Bearer " + access)
        body?.let { builder.post(it.toString().toRequestBody("application/json".toMediaType())) }
        http.newCall(builder.build()).execute().use { response ->
            if (response.code == 401) {
                val token = prefs.getString("refresh", null)
                if (!refresh || token == null) { clearAccount(); error("Sign in to Flowcy.") }
                response.close()
                exchange(FormBody.Builder().add("grant_type", "refresh_token").add("refresh_token", token), true)
                return request(path, body, false)
            }
            if (response.code == 403) sync.clear()
            check(response.isSuccessful) { "Flowcy group request failed (HTTP " + response.code + ")." }
            return Json.parseToJsonElement(response.body!!.string()).jsonObject
        }
    }

    suspend fun submit(command: JsonObject) = withContext(Dispatchers.IO) {
        mutex.withLock { request(groups, buildJsonObject { put("command", command) }) }
    }

    suspend fun directory() = withContext(Dispatchers.IO) {
        mutex.withLock {
            val updates = request(groups, sync.checkpoints())
            val current = try { sync.apply(updates) } catch (e: Exception) { sync.clear(); throw e }
            val agents = request("contacts").records("contacts").filter { it.field("status") == "active" }
            buildJsonObject {
                put("groups", JsonArray(current))
                put("members", JsonArray(agents.map { agent ->
                    buildJsonObject {
                        put("id", agent.field("id")); put("name", agent.field("name"))
                        put("active", true); put("cloud", true)
                    }
                }))
            }
        }
    }
}
