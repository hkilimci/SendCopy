package com.sendcopy.app

import android.app.Application
import com.sendcopy.platform.Host

class SendCopyApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        Host.get(this)
    }
}
