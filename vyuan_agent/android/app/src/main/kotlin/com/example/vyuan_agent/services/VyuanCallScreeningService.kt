package com.example.vyuan_agent.services

import android.telecom.Call
import android.telecom.CallScreeningService
import android.telephony.SmsManager
import android.util.Log

/**
 * Screens incoming calls when the user makes vyuan the call-screening app.
 *
 * What it CAN do: see the caller number, let it ring, reject it, silence it.
 * What it CANNOT do: answer the call or put audio into it — that requires the
 * default-dialer role and still can't inject AI voice into a cellular call.
 */
class VyuanCallScreeningService : CallScreeningService() {

    companion object {
        private const val TAG = "VyuanCallScreening"

        /** Set by DeviceActions; consumed by the next incoming call. */
        @Volatile
        private var pendingRejectMessage: String? = null

        fun requestReject(message: String) {
            pendingRejectMessage = message
        }
    }

    override fun onScreenCall(details: Call.Details) {
        val isIncoming = details.callDirection == Call.Details.DIRECTION_INCOMING
        val msg = pendingRejectMessage

        if (isIncoming && msg != null) {
            pendingRejectMessage = null
            respondToCall(
                details,
                CallResponse.Builder()
                    .setDisallowCall(true)
                    .setRejectCall(true)
                    .setSilenceCall(true)
                    .setSkipCallLog(false)
                    .setSkipNotification(false)
                    .build(),
            )
            sendSms(details, msg)
            return
        }

        respondToCall(
            details,
            CallResponse.Builder()
                .setDisallowCall(false)
                .setSilenceCall(false)
                .build(),
        )
    }

    private fun sendSms(details: Call.Details, message: String) {
        val number = details.handle?.schemeSpecificPart ?: return
        try {
            getSystemService(SmsManager::class.java)
                .sendTextMessage(number, null, message, null, null)
        } catch (e: Exception) {
            Log.w(TAG, "reject SMS failed: ${e.message}")
        }
    }
}
