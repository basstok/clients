package com.basstok.app

import com.basstok.app.secure.XmppChatLine

internal fun secureMessageDate(line: XmppChatLine): String = relative(line.at.toString())
