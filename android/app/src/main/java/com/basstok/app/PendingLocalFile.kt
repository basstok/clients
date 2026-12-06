package com.basstok.app

import java.io.File

private const val MaximumQuarantinedRecordingCleanupPerPass = 64
private const val PendingRecordingDirectoryName = "pending-call-recordings"
private const val PendingAssetDirectoryName = "Basstok/PendingAssets"

internal fun pendingCallRecordingDirectory(filesDirectory: File): File =
    File(filesDirectory, PendingRecordingDirectoryName)

internal fun pendingAssetDirectory(filesDirectory: File): File =
    File(filesDirectory, PendingAssetDirectoryName)

internal fun discardQuarantinedCallRecording(
    filesDirectory: File,
    file: File,
): Boolean {
    val directory = runCatching {
        pendingCallRecordingDirectory(filesDirectory).canonicalFile
    }.getOrNull() ?: return false
    val candidate = runCatching { file.canonicalFile }.getOrNull() ?: return false
    if (candidate.parentFile != directory ||
        !candidate.name.startsWith("basstok-call-") ||
        candidate.extension !in setOf("mp4", "m4a")) return false
    return !candidate.exists() || candidate.delete() && !candidate.exists()
}

/**
 * Recording files have no ambient retry authority. This app-private directory
 * is their cleanup quarantine, and every fresh process sweeps a bounded batch
 * before any file can become reachable by a new call controller.
 */
internal fun sweepQuarantinedCallRecordings(filesDirectory: File): Boolean {
    val directory = pendingCallRecordingDirectory(filesDirectory)
    if (!directory.exists()) return true
    if (!directory.isDirectory) return false
    val files = directory.listFiles() ?: return false
    val batch = files.take(MaximumQuarantinedRecordingCleanupPerPass)
    val cleaned = batch.all { discardQuarantinedCallRecording(filesDirectory, it) }
    return cleaned && files.size <= MaximumQuarantinedRecordingCleanupPerPass &&
        directory.listFiles()?.isEmpty() == true
}

internal fun sweepQuarantinedPendingAssets(
    filesDirectory: File,
    ownedFileNames: Set<String> = emptySet(),
): Boolean {
    val directory = pendingAssetDirectory(filesDirectory)
    if (!directory.exists()) return true
    if (!directory.isDirectory) return false
    val canonicalDirectory = runCatching { directory.canonicalFile }
        .getOrNull() ?: return false
    val files = directory.listFiles() ?: return false
    val unowned = files.filterNot { it.name in ownedFileNames }
    val batch = unowned.take(MaximumQuarantinedRecordingCleanupPerPass)
    val cleaned = batch.all { file ->
        val candidate = runCatching { file.canonicalFile }.getOrNull()
        candidate != null && candidate.parentFile == canonicalDirectory &&
            (!candidate.exists() || candidate.delete() && !candidate.exists())
    }
    val remaining = directory.listFiles() ?: return false
    return cleaned && unowned.size <= MaximumQuarantinedRecordingCleanupPerPass &&
        remaining.all { it.name in ownedFileNames }
}
