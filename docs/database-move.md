# Moving the database to the shared cluster

The app runs on one of two databases:

- local: the `postgresql` StatefulSet in its own namespace (URL in `STAGING_DATABASE_URL` / `PROD_DATABASE_URL`)
- shared: the `tamagotchi` database on the shared cluster (URL in `STAGING_SHARED_DATABASE_URL` / `PROD_SHARED_DATABASE_URL`)

The password of the shared role lives in the k3s-infra SOPS files; both repositories
must hold the same value.

Everything runs through the **Database Move** workflow. A deploy keeps the app on
whichever database it is on.

## Steps

1. Back up and restore-test, with the app running:
   `gh workflow run db-move.yml -f environment=staging -f action=backup`
2. Move: `gh workflow run db-move.yml -f environment=staging -f action=to-shared`
   The app stops, a fresh dump is restore-tested, loaded into the shared database and
   compared table by table, and the app starts on the shared database. If any step or
   the health check fails, the app goes back to the local database by itself.
3. Smoke test the public URL.

For production add `-f environment=production -f confirm=production`.

## Switch back

`gh workflow run db-move.yml -f environment=staging -f action=to-local`

This changes one value, the app's database URL, and restarts the app on the local
database, which the move never writes to. Rows written to the shared database after
the move stay there and are not copied back, so switch back soon or copy them by hand.
Running `to-shared` again overwrites the shared database with the local one.

## Retiring the local database

After the shared database has had a successful backup and restore: put the shared URL
in `*_DATABASE_URL`, delete the StatefulSet, its volume, the `db-move-backup` volume,
this workflow and the database check in the deploy workflows.
