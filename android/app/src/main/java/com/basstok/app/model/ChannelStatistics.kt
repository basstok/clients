package com.basstok.app.model

import org.json.JSONObject
import java.time.LocalDate
import java.time.ZoneOffset

// Positional arrays are the server's
// closed vocabulary; counts are estimates/observations, never billing or people.
internal data class ChannelStatistics(
    val historyLoaded: Boolean,
    val totals: TrafficCounts,
    val days: List<TrafficDay>,
) {
    fun today(epochDay: Long = LocalDate.now(ZoneOffset.UTC).toEpochDay()): TrafficDay? =
        days.singleOrNull { it.day == epochDay }
}
internal data class TrafficDay(val day: Long, val estimatedVisitors: Long, val counts: TrafficCounts)
internal data class TrafficPath(val path: String, val views: Long)
internal data class TrafficCounts(
    val requests: Long, val responses: Long, val clientErrors: Long, val serverErrors: Long,
    val incomplete: Long, val bodyBytes: Long, val pageviews: Long,
    val browsers: List<Long>, val devices: List<Long>, val referrals: List<Long>,
    val paths: List<TrafficPath>, val details: TrafficDetails?,
)
internal data class TrafficResourceCounts(
    val requests: Long, val responses: Long, val successful: Long, val redirects: Long,
    val clientErrors: Long, val serverErrors: Long, val otherStatus: Long, val notFound: Long,
    val incomplete: Long, val bodyBytes: Long, val aiBlocked: Long,
)
internal data class TrafficDetails(
    val resources: List<TrafficResourceCounts>, val notFoundCauses: List<Long>, val visits: TrafficVisits,
    // Apple, Android, other; absent on older snapshots.
    val clients: List<TrafficResourceCounts>?,
) {
    val classifiedRequests get() = resources.map { it.requests }.checkedTotal()
    val notFound get() = resources.map { it.notFound }.checkedTotal()
    val aiBlocked get() = resources.map { it.aiBlocked }.checkedTotal()
    val classifiedClientRequests get() = clients?.map { it.requests }?.checkedTotal()
}
internal data class TrafficVisits(
    val measuredPageviews: Long, val estimatedVisits: Long, val engagedVisits: Long,
    val entryReferrals: List<Long>, val entryPaths: List<TrafficPath>,
)

private fun Iterable<Long>.checkedTotal(): Long = fold(0L) { total, count -> Math.addExact(total, count) }

private fun JSONObject.count(name: String): Long = requiredLong(name, minimum = 0)

private fun JSONObject.counts(name: String, size: Int): List<Long> {
    val array = getJSONArray(name)
    require(array.length() == size)
    return List(size) { index ->
        val raw = array.get(index)
        require(raw is Number)
        requireNotNull(raw.toString().toLongOrNull()).also { require(it >= 0) }
    }
}

private fun JSONObject.paths(name: String, limit: Int, pathBytes: Int): List<TrafficPath> {
    val array = getJSONArray(name)
    require(array.length() <= limit)
    val rows = List(array.length()) { index ->
        val record = array.getJSONObject(index)
        val path = record.get("path") as? String ?: error("Invalid public path")
        require(path.length in 1..pathBytes && path.startsWith('/') && !path.startsWith("//") &&
            path.all { it.code in 33..126 && it !in "?#\\" })
        TrafficPath(path, record.requiredLong("views", minimum = 1))
    }
    require(rows.distinctBy { it.path }.size == rows.size)
    return rows
}

private fun trafficResource(v: JSONObject) = TrafficResourceCounts(
    v.count("requests"), v.count("responses"), v.count("successful"), v.count("redirects"),
    v.count("client_errors"), v.count("server_errors"), v.count("other_status"), v.count("not_found"),
    v.count("incomplete"), v.count("body_bytes"), v.count("ai_blocked"),
).also {
    require(it.responses <= it.requests && it.incomplete <= it.requests &&
        listOf(it.successful, it.redirects, it.clientErrors, it.serverErrors, it.otherStatus).checkedTotal() == it.responses &&
        it.notFound <= it.clientErrors && it.aiBlocked <= it.clientErrors - it.notFound)
}

private fun trafficDetails(v: JSONObject): TrafficDetails {
    val resources = v.getJSONArray("resources")
    require(resources.length() == 10)
    val visits = v.getJSONObject("visits")
    val clients = v.optionalArray("clients")?.let { values ->
        require(values.length() == 3)
        List(3) { trafficResource(values.getJSONObject(it)) }
    }
    return TrafficDetails(List(10) { trafficResource(resources.getJSONObject(it)) }, v.counts("not_found_causes", 6),
        TrafficVisits(visits.count("measured_pageviews"), visits.count("estimated_visits"), visits.count("engaged_visits"),
            visits.counts("entry_referrals", 5), visits.paths("entry_paths", 8, 256)), clients).also { result ->
        result.classifiedClientRequests?.let { require(it <= result.classifiedRequests) }
        require(result.notFoundCauses.checkedTotal() == result.notFound &&
            result.visits.estimatedVisits <= result.visits.measuredPageviews &&
            result.visits.engagedVisits <= result.visits.estimatedVisits &&
            result.visits.entryReferrals.checkedTotal() == result.visits.estimatedVisits &&
            result.visits.entryPaths.map { it.views }.checkedTotal() <= result.visits.estimatedVisits)
    }
}

private fun trafficCounts(v: JSONObject) = TrafficCounts(
    v.count("requests"), v.count("responses"), v.count("client_errors"), v.count("server_errors"),
    v.count("incomplete"), v.count("body_bytes"), v.count("pageviews"),
    v.counts("browsers", 3), v.counts("devices", 4), v.counts("referrals", 5),
    v.paths("paths", 16, 512), v.optionalObject("details")?.let(::trafficDetails),
).also { counts ->
    require(counts.responses <= counts.requests && counts.incomplete <= counts.requests &&
        counts.clientErrors <= counts.responses && counts.serverErrors <= counts.responses - counts.clientErrors &&
        counts.pageviews <= counts.responses && counts.browsers.checkedTotal() == counts.pageviews &&
        counts.devices.checkedTotal() == counts.browsers[0] && counts.referrals.checkedTotal() == counts.browsers[0] &&
        counts.paths.map { it.views }.checkedTotal() <= counts.pageviews)
    counts.details?.let { details ->
        require(details.classifiedRequests <= counts.requests &&
            details.resources.map { it.responses }.checkedTotal() <= counts.responses &&
            details.resources.map { it.clientErrors }.checkedTotal() <= counts.clientErrors &&
            details.resources.map { it.serverErrors }.checkedTotal() <= counts.serverErrors &&
            details.resources.map { it.incomplete }.checkedTotal() <= counts.incomplete &&
            details.resources.map { it.bodyBytes }.checkedTotal() <= counts.bodyBytes &&
            details.visits.measuredPageviews <= counts.browsers[0] &&
            details.visits.measuredPageviews <= details.resources.map { it.successful }.checkedTotal())
        // Force every derived count through checked arithmetic during admission.
        require(details.aiBlocked <= counts.clientErrors)
    }
}

internal fun decodeChannelStatistics(value: JSONObject): ChannelStatistics {
    val array = value.getJSONArray("days")
    require(array.length() <= 7)
    val days = List(array.length()) { index ->
        val day = array.getJSONObject(index)
        TrafficDay(day.requiredLong("day", minimum = 0, maximum = LocalDate.MAX.toEpochDay()),
            day.count("estimated_visitors"), trafficCounts(day)).also { require(it.estimatedVisitors <= it.counts.browsers[0]) }
    }.sortedByDescending { it.day }
    require(days.distinctBy { it.day }.size == days.size)
    require(days.isEmpty() || days.first().day - days.last().day <= 6)
    return ChannelStatistics(value.requiredBoolean("history_loaded"), trafficCounts(value.getJSONObject("totals")), days)
}
