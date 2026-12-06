-- SPDX-License-Identifier: Apache-2.0
-- Exits 0 when a calendar holds an event called "Bench" on the given day (YYYY-MM-DD) from 10:00 to 11:00.
on run argv
	set {y, m, d} to words of (item 1 of argv)
	set dayStart to current date
	set year of dayStart to y as integer
	set month of dayStart to m as integer
	set day of dayStart to d as integer
	set time of dayStart to 0
	set dayEnd to dayStart + 1 * days
	tell application "Calendar"
		repeat with c in calendars
			set found to (every event of c whose summary is "Bench" and start date ≥ dayStart and start date < dayEnd)
			repeat with e in found
				if hours of (start date of e) is 10 and hours of (end date of e) is 11 then return "ok"
			end repeat
		end repeat
	end tell
	error "No Bench event at 10:00 to 11:00 on " & (item 1 of argv) number 1
end run
