FROM pytorch/pytorch:2.11.0-cuda12.8-cudnn9-runtime@sha256:eee11b3b3872a8c838e35ef48f08b2d5def2080902c7f666831310ca1a0ef2be
# Reuse the image's pip and CUDA wheels, but install only into the virtual environment.
RUN python3 -m venv --system-site-packages --without-pip /opt/borgvr-venv
ENV PATH="/opt/borgvr-venv/bin:${PATH}"
RUN python3 -m pip install --no-cache-dir transformers==5.26.0 accelerate fastapi uvicorn pillow scipy einops 'rembg[cpu]'
WORKDIR /opt/orient
ADD https://github.com/SpatialVision/Orient-Anything-V2/archive/73b11c9dc83e84daeb563d0c766831f2c66b0a18.tar.gz /tmp/orient.tar.gz
RUN tar -xzf /tmp/orient.tar.gz --strip-components=1 --wildcards '*/vision_tower.py' '*/utils/*' '*/vggt/*' && \
    python3 -c "import fastapi, uvicorn, torch, torchvision; assert torch.version.cuda; from vision_tower import VGGT_OriAny_Ref; from utils.app_utils import inf_single_batch; from transformers import AutoModelForImageTextToText, AutoProcessor"
ENV PYTHONPATH=/opt/orient
