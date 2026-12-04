-- countries and companies; a person belongs to a company
CREATE TABLE country (
  id_   integer primary key AUTOINCREMENT,
  code_ text not null
);

CREATE TABLE company (
  id_         integer primary key AUTOINCREMENT,
  name_       text not null,
  country_id_ integer references country (id_)
);

ALTER TABLE person ADD COLUMN company_id_ integer references company (id_);
