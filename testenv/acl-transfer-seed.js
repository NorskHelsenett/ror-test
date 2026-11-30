const target = db.getSiblingDB("nhn-ror");
const identifier = "e2e-snapshot";
const crypto = require("crypto");
if (target.apikeys.countDocuments({identifier}) !== 0 ||
    target.acl.countDocuments({_id: identifier}) !== 0) {
  throw new Error("ACL transfer fixture collision");
}
target.apikeys.insertOne({
  _id: ObjectId("eeeeeeeeeeeeeeeeeeeeee01"), identifier, type: "Service",
  hash: crypto.createHash("sha512").update(`${identifier}-synthetic-onlysynthetic-only`).digest("hex"),
  expires: ISODate("2099-01-01T00:00:00Z"), created: ISODate("2026-01-01T00:00:00Z")
});
target.acl.insertOne({
  _id: identifier, version: 3, group: `${identifier}@service.ror.system`,
  scope: "ror", subject: "acl", access: ["ror:acl:snapshot:read"],
  created: ISODate("2026-01-01T00:00:00Z")
});
