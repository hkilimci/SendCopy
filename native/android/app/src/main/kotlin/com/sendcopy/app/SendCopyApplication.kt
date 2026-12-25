package com.sendcopy.app

import android.app.Application
import com.sendcopy.platform.GitHubUpdater
import com.sendcopy.platform.Host

class SendCopyApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        Host.get(this, if (BuildConfig.UPDATES != "") GitHubUpdater(this, BuildConfig.VERSION_NAME, BuildConfig.UPDATES) else null)
    }
}
