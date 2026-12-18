/* orders with items (has_many) and posts with tags (many_to_many) */
CREATE TABLE product (
  id_   integer primary key AUTOINCREMENT,
  name_ text not null
);

CREATE TABLE orders (
  id_   integer primary key AUTOINCREMENT,
  code_ text not null
);

CREATE TABLE order_item (
  id_         integer primary key AUTOINCREMENT,
  order_id_   integer not null references orders (id_),
  product_id_ integer references product (id_),
  name_       text not null,
  qty_        integer
);

CREATE TABLE post (
  id_    integer primary key AUTOINCREMENT,
  title_ text not null
);

CREATE TABLE tag (
  id_   integer primary key AUTOINCREMENT,
  name_ text not null
);

CREATE TABLE post_tag (
  post_id integer not null references post (id_),
  tag_id  integer not null references tag (id_)
);
