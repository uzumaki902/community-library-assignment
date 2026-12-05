Notes - Community Library Assignment
1. Problems I found in Part 1

Problem 1 - Tables created in the wrong order (loud error) loans pointed to the books table, but books was created after it. Postgres can't link to a table that doesn't exist yet, so the file failed. Fix: I moved the books table above loans.

Problem 2 - A typo in a column name (loud error) The loans table had a column called ratng, but the check line right below it used rating. That column didn't exist, so it failed. Fix: I renamed the column to rating.

Problem 3 - The public could not see any books (silent, no error) The file turned on row level security for books but never added a policy for it. With security on and no policy, Postgres hides every row. The file ran fine and all three PASS lines printed, but a visitor got an empty list. How I noticed: the comments say the catalogue must be public, and the assignment said to check "from outside the SQL Editor". So I called the books address with the public key instead of trusting the PASS lines. Fix: I added a policy that lets anyone (logged in or not) read books. I left members and loans private on purpose.

2. Hardest problem to spot

Problem 3, by far. It gives no error message and the PASS lines still print. The reason: the SQL Editor runs with a powerful role that skips security rules, so it always sees all 8 books. The problem only shows up when you ask the way a real visitor does. I would never have found it by reading error messages.

3. Why I designed reservations this way
A status column (open, notified, fulfilled, cancelled) instead of deleting rows. One row tells the whole story of a reservation, and we keep history.
A partial unique index on (member, book) that only applies while the reservation is open or notified. This stops the same member reserving the same book twice, and the database enforces it, not the app. A normal unique rule would have blocked someone from ever reserving that book again, even after cancelling.
Only fully borrowed books can be reserved. A book has several copies, so the database compares copies out on loan with copies_total. If a copy is on the shelf, you should just borrow it. (My first draft only checked if any copy was out. I caught that mistake and fixed it.)
Notify on return, done in the database. When a loan gets a return date, the oldest open reservation for that book becomes "notified". It works no matter which app marks the book returned, and the person who waited longest goes first.
Security matches the rest of the database. Members see, create and cancel only their own reservations. The public gets nothing. There is no delete, only cancel.
4. What I could not finish / where I got stuck
No real email or message is sent. The database marks a reservation "notified", but nothing actually emails the member. That would need another Edge Function or a database webhook, which I did not build.
Small timing gap in reservations. The "all copies out" check and the insert are separate steps. If a copy is returned at the exact same moment someone reserves, a reservation could slip through. Fixing it fully means locking the book row.
Popular books are counted in code, not SQL. The function reads all loans and counts them in JavaScript. That is fine for a small library, but a big one should use a SQL group by.
The function uses the service role key (set by Supabase, never in my code or in the HTML) because loans is private and the public key can't count it. Only titles, authors and counts leave the function. I also turned off "Verify JWT" so the function can be called directly.
Things I want to be honest about: I used AI to help write and review the code. I checked the results myself by running the migration, calling the function and opening the page. [EDIT THIS LINE: add anything that did not work for you, or delete this line.]