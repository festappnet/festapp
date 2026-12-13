const catalogueDay = new Intl.DateTimeFormat('sv-SE', { timeZone: 'Europe/Prague' });

function localDay(instant) {
    return Date.parse(catalogueDay.format(instant));
}

function addDays(day, offset) {
    const result = new Date(day);
    result.setUTCDate(result.getUTCDate() + offset);
    return result.getTime();
}

export function getDateFilter(range, now) {
    if (range === 'all') return () => true;
    const today = localDay(now);
    const weekday = (new Date(today).getUTCDay() + 6) % 7;
    const monday = addDays(today, -weekday);
    const start = range === 'weekend' ? addDays(monday, 5) : today;
    const end = range === 'month' ? addDays(today, 30) : addDays(monday, 7);

    return occasion => {
        if (!occasion.start_time) return false;
        const startsAt = new Date(occasion.start_time).getTime();
        const endsAt = occasion.end_time ? new Date(occasion.end_time).getTime() : NaN;
        if (!Number.isFinite(startsAt)) return false;
        const firstDay = localDay(startsAt);
        // An event ending exactly at midnight does not occupy the next day.
        const lastDay = localDay(endsAt > startsAt ? endsAt - 1 : startsAt);
        return firstDay < end && lastDay >= start;
    };
}
