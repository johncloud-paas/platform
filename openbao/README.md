Next step: initialise and unseal the vault:
```
docker exec -it openbao-app-1 bao operator init
docker exec -it openbao-app-1 bao operator unseal   # run 3 times, a different key each time
```
