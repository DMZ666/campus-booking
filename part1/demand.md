# Campus Resource Reservation System — Requirements Specification (Final)

## 1. Overview
This system is an on-campus resource reservation platform for faculty and students, supporting individual and group bookings, capacity management, conflict checking, and a waitlist queue. Users must log in with their campus account to make a reservation; the student ID is retrieved automatically at booking, and no contact information is required.

## 2. Booking Parties and Approval
### 2.1 Individual Booking
- Individual bookings require no additional approval and can be submitted directly after logging in with the campus account.

### 2.2 Group Booking
- A group booking must first be applied for and approved by the relevant department of the faculty/school. The approval process takes place offline; the system only records the outcome (approved / rejected).
- A group booking must be completed and entered into the system at least three days in advance.
- No group size, member list, or other additional information is recorded for a group booking.

### 2.3 Group Occupancy Rules
- Once a group booking is entered, the entire venue for that time slot is occupied by the group; no individual booking can be made afterward.
- Any existing individual bookings for that slot are cancelled and the affected users are notified.
- Individual bookings displaced by a group booking are directly set to "Cancelled" and added to the notification list; they are not moved to the waitlist.

## 3. Date and Time Slot Rules
### 3.1 Date and Slot Hierarchy
- A reservation first selects a date, then chooses time slots within that day.
- Each day is divided into 24 hourly slots (00:00–24:00). Certain slots (e.g., early morning, late night) are not bookable.

### 3.2 Minimum Booking Unit
- The minimum bookable unit is **half an hour**; booking start and end times must fall on the hour or half hour.
- One booking may span consecutive half-hour slots.

### 3.3 Availability Check
- The entire span covered by a booking must be available; if any half-hour segment within the span is full, the whole span cannot be selected.

## 4. Bookable Resource Types
Resources are divided into the following seven types. The user first selects a type, then selects a specific venue under that type; venue attributes differ across types:

1. Outdoor / External Space
2. Sports Venue (Gymnasium)
3. Computer Lab
4. Multimedia Classroom
5. Study Room
6. Discussion / Seminar Room
7. Live Streaming Room

## 5. Capacity and Remaining Quota
- Capacity limits are defined hierarchically by "type → specific venue → time slot".
- Capacity is based on the **total capacity of that venue for that slot**.
- The booking interface displays the remaining available seats for each venue/slot.

## 6. Conflict Checking
### 6.1 Course Conflict
- Course conflict checking applies only to **multimedia classrooms** and **computer labs**.
- A scheduled-course table is maintained in the system, recording only whether a venue slot is **occupied / free** (course name, instructor, class, and other details are not stored).
- A booking must not overlap with a slot marked occupied in the scheduled-course table.

### 6.2 Group Booking Conflict
- A booking must not overlap with an already entered group booking.

## 7. Booking Constraints
### 7.1 Concurrent Active Bookings
- A user may hold at most **3 active booking records** at any time (counted by booking records, not by half-hour slots).

### 7.2 Single Booking Duration
- Multimedia classrooms and study rooms: no limit on a single booking duration.
- All other resource types: a single booking must not exceed **3 hours** in total (accumulated across consecutive half-hour slots).

## 8. Waitlist and Promotion Rules
### 8.1 Waitlist Admission
- When a venue slot is full, subsequent requests enter the waitlist queue.
- The waitlist capacity limit = total capacity of that venue slot × 20%, **rounded up** to the nearest integer.

### 8.2 Queueing and Promotion
- The waitlist is ordered first-come, first-served (FIFO).
- When a seat becomes available, the user at **waitlist position 1** is automatically granted the seat and their status changes to "Promoted"; no confirmation from the user is required.
- After promotion, the positions of all remaining waitlisted users shift forward by one.
- Promotion only writes a record to the notification list; actual message push is out of scope for this project.

### 8.3 Cancellation and Release
- When an active booking is cancelled, its status changes to "Cancelled", the seat is released, and the waitlist promotion process is triggered.
- No-show after the booking slot expires does **not** release the booked slot and does **not** trigger waitlist promotion.

## 9. Booking Status Set
A booking record may be in one of the following statuses:

| Status | Meaning |
|---|---|
| Confirmed | Booking successful; seat occupied |
| Waitlisted | In the waitlist queue; current waitlist position recorded |
| Cancelled | Booking cancelled (by the user or displaced by a group booking) |
| Completed | Automatically marked by the system after the slot ends; attendance is not checked |
| Promoted | Seat obtained automatically through waitlist promotion |

## 10. Notification List
- The notification list is a table recording: notifyee student ID, booking time, booking venue.
- Records are written for scenarios such as displacement by a group booking and waitlist promotion. Only recording is implemented in this project; actual push notification is not implemented.

## 11. Other Conventions
- The system is an on-campus internal system requiring campus account login; identity and student ID are read automatically from the login session, and contact details are not entered manually.
- Non-core information such as contact details, purpose of use, and attachments is not recorded.
- "Completed" is marked automatically by the system after the booking slot ends; attendance is not recorded.
