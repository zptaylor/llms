FROM mcr.microsoft.com/presidio-analyzer:latest
RUN pip install --no-cache-dir https://github.com/explosion/spacy-models/releases/download/en_core_web_sm-3.8.0/en_core_web_sm-3.8.0-py3-none-any.whl && sed -i "s/en_core_web_lg/en_core_web_sm/" /app/presidio_analyzer/conf/default.yaml
