package com.basstok.app

internal object CallAudioOwnership {
    private var current: Lease? = null

    @Synchronized fun acquire(): Lease {
        check(current == null) { "Call audio is already in use" }
        return Lease().also { current = it }
    }

    internal class Lease internal constructor() : AutoCloseable {
        override fun close() = synchronized(CallAudioOwnership) {
            if (current === this) current = null
        }
    }
}
