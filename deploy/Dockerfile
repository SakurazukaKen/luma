FROM python:3.12-slim
RUN apt-get update && apt-get install -y --no-install-recommends openssl && rm -rf /var/lib/apt/lists/*
RUN pip install --no-cache-dir 'psycopg[binary]==3.2.10' 'exifread==3.5.1' 'pillow==13.0.0' 'pillow-heif==1.9.0' 'rawpy==0.28.0'
COPY server.py ai_paths.py archives.py devices.py backup_verify.py device_client.py ingest.py renditions.py protection.py jobs.py dispatch_jobs.py face_groups.py face_regroup.py face_history.py rated_jobs.py scheduler.py job_input.py job_results.py mirror.py query_cpu.py ratings.py photo_sets.py people.py views.py poses.py surface_store.py /
USER 99:100
ENTRYPOINT ["python","/server.py"]
