package io.github.ccch1mneyyy.dsh_app.phone.background

import io.github.ccch1mneyyy.dsh_app.phone.background.BackgroundPolicy.Viewport
import io.github.ccch1mneyyy.dsh_app.phone.background.BackgroundPolicy.ViewportMetrics
import org.junit.Assert.*
import org.junit.Test

class BackgroundViewportTest {
    @Test fun presetsSwapAxesWithoutChangingPixelBudget() {
        val portrait = checkNotNull(Viewport.PORTRAIT.metrics { error("No main display query") })
        val landscape = checkNotNull(Viewport.LANDSCAPE.metrics { error("No main display query") })
        assertEquals(320, portrait.densityDpi); assertEquals(320, landscape.densityDpi)
        assertEquals(720, portrait.width); assertEquals(1600, portrait.height)
        assertEquals(portrait.height, landscape.width); assertEquals(portrait.width, landscape.height)
        assertEquals(1_152_000, portrait.width * portrait.height)
        assertEquals(1_152_000, landscape.width * landscape.height)
    }

    @Test fun devicePresetSamplesTheCurrentMainScreenOnceAndKeepsItsOrientation() {
        val viewport = checkNotNull(Viewport.parse("device"))
        var reads = 0
        val portrait = viewport.metrics { reads++; ViewportMetrics(1080, 2376, 440) }
        assertEquals(1, reads)
        assertEquals(ViewportMetrics(1080, 2376, 440), portrait)
        assertEquals(ViewportMetrics(2376, 1080, 440), viewport.metrics { ViewportMetrics(2376, 1080, 440) })
        assertEquals(ViewportMetrics(1080, 2376, 440), portrait)
        assertNull(viewport.metrics { null })
        assertNull(viewport.metrics { ViewportMetrics(1080, 0, 320) })
        assertNull(viewport.metrics { ViewportMetrics(1080, 1920, 0) })
    }

    @Test fun highResolutionScreensScalePixelsAndDensityTogetherWithinExistingBounds() {
        fun fit(w: Int, h: Int) = Viewport.DEVICE.metrics { ViewportMetrics(w, h, 560) }
        assertEquals(ViewportMetrics(1080, 2400, 420), fit(1440, 3200))
        assertEquals(ViewportMetrics(2400, 1080, 420), fit(3200, 1440))
        assertEquals(ViewportMetrics(1080, 1080, 420), fit(1440, 1440))
        assertEquals(ViewportMetrics(1080, 3240, 420), fit(1440, 4800))
    }

    @Test fun deviceLandscapeSwapsOnlyPortraitDimensionsAndKeepsTheFittedDensity() {
        val viewport = checkNotNull(Viewport.parse("deviceLandscape"))
        var reads = 0
        val expected = ViewportMetrics(2347, 1080, 432)
        assertEquals(expected, viewport.metrics { reads++; ViewportMetrics(1200, 2608, 480) })
        assertEquals(1, reads)
        assertEquals(expected, viewport.metrics { ViewportMetrics(2608, 1200, 480) })
        assertEquals(ViewportMetrics(3240, 1080, 420), viewport.metrics { ViewportMetrics(1440, 4800, 560) })
        assertNull(viewport.metrics { null })
        assertFalse(viewport.supported(1, 1))
        assertFalse(viewport.supported(1, null, 1))
        assertFalse(viewport.supported(1, 1, "1"))
        assertTrue(viewport.supported(1, 1, 1))
    }

    @Test fun legacyLaunchCannotSilentlySubstitutePortraitForAnotherPreset() {
        assertTrue(Viewport.PORTRAIT.supported(null, null))
        assertTrue(Viewport.LANDSCAPE.supported(1, null))
        assertFalse(Viewport.LANDSCAPE.supported(null, null))
        for (version in listOf(null, 0, true, "1", 1L, 2)) {
            assertFalse(Viewport.DEVICE.supported(1, version))
            assertFalse(Viewport.DEVICE.supported(version, 1))
        }
        assertTrue(Viewport.DEVICE.supported(1, 1))
    }

    @Test fun arbitrarySizesCaseVariantsAndWrongTypesAreNotPresets() {
        for (value in listOf(null, "", "LANDSCAPE", "720x1600", "square", true, 1)) {
            assertNull(BackgroundPolicy.Viewport.parse(value))
        }
        assertEquals(BackgroundPolicy.Viewport.PORTRAIT, BackgroundPolicy.Viewport.parse("portrait"))
        assertEquals(BackgroundPolicy.Viewport.LANDSCAPE, BackgroundPolicy.Viewport.parse("landscape"))
    }

    @Test fun oldAspectRequestsKeepTheirPortraitSemantics() {
        assertArrayEquals(intArrayOf(720, 1600), BackgroundPolicy.displaySize(720, 9, 20))
        assertArrayEquals(intArrayOf(720, 1600), BackgroundPolicy.displaySize(720, 20, 9))
        assertArrayEquals(intArrayOf(360, 800), BackgroundPolicy.displaySize(360, 9, 20))
    }
}
