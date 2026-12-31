package com.stevcao.nas_app

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract as DC
import android.provider.DocumentsContract.Document as Doc
import java.io.File
import java.util.UUID
import java.security.DigestInputStream
import java.security.MessageDigest
import java.io.InputStream
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private var picker: MethodChannel.Result? = null
    private val worker = Executors.newSingleThreadExecutor()
    private val grants = Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
    override fun onDestroy() {
        worker.shutdown()
        super.onDestroy()
    }

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        MethodChannel(engine.dartExecutor.binaryMessenger, "nas/transfer-folders").setMethodCallHandler { call, reply ->
            if (call.method == "pick") {
                if (picker != null) { reply.success(null); return@setMethodCallHandler }
                picker = reply
                startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).addFlags(
                    grants or Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or Intent.FLAG_GRANT_PREFIX_URI_PERMISSION), 2207)
            } else {
                worker.execute {
                    try {
                        val tree = Uri.parse(call.argument<String>("token")!!)
                        val root = DC.getTreeDocumentId(tree)
                        val value: Any? = when (call.method) {
                            "list" -> scan(tree, root)
                            "snapshot" -> {
                                val uri = DC.buildDocumentUriUsingTree(tree, call.argument<String>("doc")!!)
                                val initial = stamp(uri)
                                val expected = (call.argument<Number>("mtime")!!.toLong() to
                                    call.argument<Number>("size")!!.toLong())
                                require(initial == expected) { "文件在扫描后已修改，请重新扫描" }
                                contentResolver.openInputStream(uri)!!.use { input ->
                                    File(call.argument<String>("file")!!).outputStream().use { input.copyTo(it) }
                                }
                                require(stamp(uri) == initial) { "复制期间文件已修改" }
                                null
                            }
                            "publish" -> {
                                publish(tree, root, call.argument<List<String>>("parts")!!, File(call.argument<String>("file")!!))
                                null
                            }
                            else -> error("未知目录操作")
                        }
                        runOnUiThread { reply.success(value) }
                    } catch (e: Exception) {
                        runOnUiThread { reply.error("directory", e.message ?: "请重新授权目录", null) }
                    }
                }
            }
        }
    }

    @Deprecated("Activity result API")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != 2207) { super.onActivityResult(requestCode, resultCode, data); return }
        val reply = picker ?: return
        picker = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) { reply.success(null); return }
        try {
            contentResolver.takePersistableUriPermission(uri, data.flags and grants)
            reply.success(mapOf("token" to uri.toString(), "label" to DC.getTreeDocumentId(uri)))
        } catch (e: Exception) { reply.error("permission", e.message, null) }
    }

    private data class Child(val id: String, val name: String, val folder: Boolean, val size: Long, val modified: Long)

    private fun stamp(uri: Uri): Pair<Long, Long> =
        contentResolver.query(uri, arrayOf(Doc.COLUMN_LAST_MODIFIED, Doc.COLUMN_SIZE), null, null, null)?.use {
            check(it.moveToFirst()) { "源文件已移走" }
            it.getLong(0) to (if (it.isNull(1)) -1L else it.getLong(1))
        } ?: error("源文件不可读")

    private fun children(tree: Uri, id: String): List<Child> {
        val uri = DC.buildChildDocumentsUriUsingTree(tree, id)
        val columns = arrayOf(Doc.COLUMN_DOCUMENT_ID, Doc.COLUMN_DISPLAY_NAME, Doc.COLUMN_MIME_TYPE,
                              Doc.COLUMN_SIZE, Doc.COLUMN_LAST_MODIFIED)
        return contentResolver.query(uri, columns, null, null, null)?.use { cursor ->
            buildList {
                while (cursor.moveToNext()) add(Child(cursor.getString(0), cursor.getString(1),
                    cursor.getString(2) == Doc.MIME_TYPE_DIR, if (cursor.isNull(3)) -1L else cursor.getLong(3),
                    cursor.getLong(4)))
            }
        } ?: error("目录不可读")
    }

    private fun scan(tree: Uri, root: String): List<Map<String, Any>> {
        val result = mutableListOf<Map<String, Any>>()
        val pending = ArrayDeque<Pair<String, List<String>>>()
        pending.add(root to emptyList())
        val seen = mutableSetOf<String>()
        while (pending.isNotEmpty()) {
            val (dir, parent) = pending.removeFirst()
            if (!seen.add(dir)) continue
            for (child in children(tree, dir)) {
                val parts = parent + child.name
                if (child.folder) pending.add(child.id to parts)
                else result.add(mapOf("doc" to child.id, "parts" to parts, "size" to child.size, "mtime" to child.modified))
            }
        }
        return result
    }

    private fun publish(tree: Uri, root: String, parts: List<String>, source: File) {
        require(parts.isNotEmpty() && parts.all { it.isNotEmpty() && it != "." && it != ".." && '/' !in it && '\\' !in it })
        var parent = root
        for (part in parts.dropLast(1)) {
            val match = children(tree, parent).firstOrNull { it.name == part }
            if (match != null) { require(match.folder) { "路径中已有同名文件" }; parent = match.id }
            else {
                val dir = DC.createDocument(contentResolver, DC.buildDocumentUriUsingTree(tree, parent),
                    Doc.MIME_TYPE_DIR, part) ?: error("无法创建目录")
                parent = DC.getDocumentId(dir)
            }
        }
        val name = parts.last()
        val existing = children(tree, parent).firstOrNull { it.name.equals(name, ignoreCase = true) }
        if (existing != null) {
            val uri = DC.buildDocumentUriUsingTree(tree, existing.id)
            if (!existing.folder && existing.name == name && (existing.size < 0 || existing.size == source.length())
                && digest(contentResolver.openInputStream(uri)!!).contentEquals(digest(source.inputStream()))) return
            error("下载目录已有内容不同的同名文件，请移走后重试")
        }
        val temporary = DC.createDocument(contentResolver, DC.buildDocumentUriUsingTree(tree, parent),
            "application/octet-stream", ".nas-${UUID.randomUUID()}.part") ?: error("无法创建临时文件")
        try {
            contentResolver.openOutputStream(temporary, "w")!!.use { out -> source.inputStream().use { it.copyTo(out) } }
            require(children(tree, parent).none { it.name.equals(name, ignoreCase = true) }) { "本地已有同名文件" }
            val saved = DC.renameDocument(contentResolver, temporary, name) ?: error("目录提供方无法完成文件重命名")
            if (children(tree, parent).none { it.id == DC.getDocumentId(saved) && it.name == name }) {
                DC.deleteDocument(contentResolver, saved)
                error("目录提供方无法保留原始文件名")
            }
        } catch (e: Exception) {
            runCatching { DC.deleteDocument(contentResolver, temporary) }
            throw e
        }
    }

    private fun digest(input: InputStream): ByteArray {
        val sha = MessageDigest.getInstance("SHA-256")
        DigestInputStream(input, sha).use { stream ->
            val buffer = ByteArray(64 * 1024)
            while (stream.read(buffer) != -1) { /* stream updates the digest */ }
        }
        return sha.digest()
    }
}
