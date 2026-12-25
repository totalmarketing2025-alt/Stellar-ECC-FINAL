package ecc.stellar.app

import org.junit.Assert.*
import org.junit.Test

class StellarNativePolicyTest {
    @Test fun duplicatesCannotExtendRinging() {
        val calls = NativeCallWindow()
        assertTrue(calls.begin("a", 100, 4000))
        assertFalse(calls.begin("a", 400, 45000))
        assertEquals(1L, calls.remaining("a", 4099))
        assertEquals(0L, calls.remaining("a", 4100))
    }

    @Test fun endBeforeOfferAndAnswerBeforeTelecom() {
        val calls = NativeCallWindow()
        calls.close("a", 100)
        assertFalse(calls.begin("a", 101, 200))
        assertTrue(calls.begin("b", 101, 4000))
        calls.close("a", 102)
        assertEquals(3999L, calls.remaining("b", 102))
        calls.close("b", 103)
        assertEquals(0L, calls.remaining("b", 104))
        assertFalse(calls.begin("b", 105, 1000))
    }

    @Test fun delayedWakesOnlyUseRemainingBudget() {
        assertEquals(0L, NativeCallWindow.budget(100, 45100))
        assertEquals(500L, NativeCallWindow.budget(100, 44600))
        assertEquals(45000L, NativeCallWindow.budget(200, 100))
        assertFalse(NativeCallWindow().begin("a", 100, 0))
    }

    @Test fun notificationTapSuppressesOnlyMatchingRepost() {
        val policy = NativeNotificationPolicy()
        val key = "a".repeat(64)
        assertFalse(policy.shouldPost(key, false, 0))
        assertFalse(policy.shouldPost("legacy", true, 0))
        assertTrue(policy.shouldPost(key, true, 0))
        policy.remember(key, 1)
        assertFalse(policy.shouldPost(key, true, 2))
        assertTrue(policy.shouldPost("b".repeat(64), true, 2))
        assertTrue(policy.shouldPost(key, true, 120001))
    }

    @Test fun wakeDuringDrainAndTokenRotationSurvivePriorCompletion() {
        val initial = SyncTicket(0, 0)
        val first = initial.next(false)
        val second = first.next(true)
        val third = second.next(false)
        assertTrue(first.pendingAfter(initial))
        assertFalse(first.pendingAfter(first))
        assertTrue(second.pendingAfter(first))
        assertEquals(1L, second.token)
        assertTrue(third.pendingAfter(second))
        assertEquals(second.token, third.token)
    }
}
