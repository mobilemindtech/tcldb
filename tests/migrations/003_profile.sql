/* a person has one profile */
CREATE TABLE profile (
  id_        integer primary key AUTOINCREMENT,
  person_id_ integer not null references person (id_),
  bio_       text
);
