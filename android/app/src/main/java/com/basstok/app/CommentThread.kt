package com.basstok.app

import com.basstok.app.model.Comment

// This orders only the loaded page
// for presentation; canonical ordering and pagination remain server-owned.
internal data class ThreadedComment(val comment: Comment, val depth: Int) {
    val needsParentContext: Boolean
        get() = comment.parentId != null && (depth == 0 || depth > 3)
}

internal fun commentThread(comments: List<Comment>): List<ThreadedComment> {
    val identities = comments.mapTo(mutableSetOf()) { it.id }
    val children = comments.groupBy { it.parentId }
    val stack = ArrayDeque(comments.filter { it.parentId !in identities }
        .asReversed().map { ThreadedComment(it, 0) })
    val visited = mutableSetOf<String>()
    val result = mutableListOf<ThreadedComment>()
    while (stack.isNotEmpty()) {
        val item = stack.removeLast()
        if (!visited.add(item.comment.id)) continue
        result.add(item)
        children[item.comment.id].orEmpty().asReversed().forEach {
            stack.addLast(ThreadedComment(it, item.depth + 1))
        }
    }
    // Defensive presentation of malformed client input cannot loop or hide it.
    comments.filter { visited.add(it.id) }.forEach { result.add(ThreadedComment(it, 0)) }
    return result
}
