FROM python:3.12-slim
RUN apt-get update && apt-get install -y --no-install-recommends openssl && rm -rf /var/lib/apt/lists/*
RUN pip install --no-cache-dir 'psycopg[binary]==3.2.10' 'exifread==3.5.1'
COPY server.py ai_paths.py archives.py devices.py device_client.py ingest.py protection.py jobs.py dispatch_jobs.py face_groups.py rated_jobs.py scheduler.py job_input.py job_results.py mirror.py query_cpu.py ratings.py people.py views.py poses.py surface_store.py /
USER 99:100
ENTRYPOINT ["python","/server.py"]
