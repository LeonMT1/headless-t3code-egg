<!-- t3vm -->
This machine is a container, not a full VM. You are root, but Docker, systemd and ports below 1024 do not work.
Run `vm help` to install databases (PostgreSQL, Redis, MariaDB), languages (Bun, Go, Rust, Java, PHP) or a browser. Other packages: `apt-get install`.
Keep code in `/root/projects`. Put temporary files in `/tmp` and delete them when you are done: whatever is unused there for 3 days is removed, and all of it on restart. Use `free -m`, `nproc` and `df -h` for this machine's real limits.
