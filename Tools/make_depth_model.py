#!/usr/bin/env python3
"""거리 추정 모델 변환기. Depth Anything V2 Small(Apache 2.0)을 1036×784 입력의 Core ML로 바꾼다.

애플이 배포하는 Core ML은 518×392로 고정돼 있어 나뭇잎이나 머리카락의 윤곽이 뭉개진다.
필요한 것: torch 2.7.0, coremltools 9.0, numpy 2.2.6, opencv-python-headless(버전이 다르면 변환하다 오류가 난다),
공식 저장소(github.com/DepthAnything/Depth-Anything-V2)와
가중치(huggingface.co/depth-anything/Depth-Anything-V2-Small의 depth_anything_v2_vits.pth).
사용법: python3 Tools/make_depth_model.py 공식저장소 가중치.pth GRCam/DepthAnythingV2Small1036.mlpackage

뉴럴 엔진에서 쓰려고 원래 모델에서 두 가지를 바꿨다. 까닭은 HISTORY.md의 2027-01-01에 있다.
- 그림을 14×14칸으로 나누는 합성곱을 FoldedPatches로 바꿨다. 그대로 두면 기기에 맞게 바꾸는 일이 10배 걸린다.
- 합성곱과 선형 층만 8비트로 줄인다. 위치 임베딩까지 줄이면 뉴럴 엔진의 결과가 0에 가깝게 깨진다.
"""
import sys

import torch
from torch import nn

WIDTH, HEIGHT = 1036, 784


class SplitAttention(nn.Module):
    """원래의 어텐션과 결과가 같다. 큰 행렬 하나 대신 헤드마다 나눠 계산해 메모리를 덜 쓰고 뉴럴 엔진에 맞춘다."""

    def __init__(self, source):
        super().__init__()
        self.heads, self.scale = source.num_heads, source.scale
        self.qkv, self.proj = self.convolution(source.qkv), self.convolution(source.proj)

    @staticmethod
    def convolution(linear):
        conv = nn.Conv2d(linear.in_features, linear.out_features, 1)
        conv.weight.data = linear.weight.data[:, :, None, None].clone()
        conv.bias.data = linear.bias.data.clone()
        return conv

    def forward(self, x):
        q, k, v = self.qkv(x.transpose(1, 2).unsqueeze(2)).chunk(3, dim=1)
        parts = []
        for q, k, v in zip(*(part.chunk(self.heads, dim=1) for part in (q * self.scale, k, v))):
            weights = torch.einsum("bchq,bkhc->bkhq", q, k.transpose(1, 3)).softmax(dim=1)
            parts.append(torch.einsum("bkhq,bchk->bchq", weights, v))
        return self.proj(torch.cat(parts, dim=1)).squeeze(2).transpose(1, 2)


class FoldedPatches(nn.Module):
    """그림을 14×14칸으로 나눠 토큰으로 바꾼다. 원래의 14칸씩 건너뛰는 합성곱과 결과가 같다.
    뉴럴 엔진에는 그런 합성곱이 없어 수많은 조각으로 쪼개진다. 칸 안의 화소를 채널로 접으면 1×1 합성곱 하나로 끝난다."""

    def __init__(self, source):
        super().__init__()
        self.conv = nn.Conv2d(3 * 14 * 14, source.out_channels, 1)
        self.conv.weight.data = source.weight.data.reshape(source.out_channels, -1, 1, 1).clone()
        self.conv.bias.data = source.bias.data.clone()

    def forward(self, x):
        rows, columns = HEIGHT // 14, WIDTH // 14
        x = x.reshape(3, rows, 14, WIDTH).permute(0, 2, 1, 3).reshape(1, 3 * 14, rows, WIDTH)
        x = x.reshape(3 * 14, rows, columns, 14).permute(0, 3, 1, 2).reshape(1, 3 * 14 * 14, rows, columns)
        return self.conv(x).flatten(2).transpose(1, 2)


class DepthModel(nn.Module):
    """0~1 RGB를 받아 거리의 역수를 준다. 가장 가까운 곳이 1, 무한히 먼 곳이 0이다."""

    def __init__(self, repository, weights):
        super().__init__()
        sys.path.append(repository)
        from depth_anything_v2.dpt import DepthAnythingV2
        self.model = DepthAnythingV2(encoder="vits", features=64, out_channels=[48, 96, 192, 384])
        self.model.load_state_dict(torch.load(weights, map_location="cpu", weights_only=True))
        encoder = self.model.pretrained
        with torch.no_grad():  # 크기가 고정이라 위치 임베딩을 미리 늘려 둔다
            tokens = torch.zeros(1, HEIGHT // 14 * (WIDTH // 14) + 1, encoder.embed_dim)
            position = encoder.interpolate_pos_encoding(tokens, HEIGHT, WIDTH).clone()
        encoder.interpolate_pos_encoding = lambda x, w, h: position
        encoder.patch_embed = FoldedPatches(encoder.patch_embed.proj)
        for block in encoder.blocks:
            block.attn = SplitAttention(block.attn)
        self.register_buffer("mean", torch.tensor([0.485, 0.456, 0.406]).view(1, 3, 1, 1))
        self.register_buffer("std", torch.tensor([0.229, 0.224, 0.225]).view(1, 3, 1, 1))
        self.eval()

    def forward(self, image):
        depth = self.model((image - self.mean) / self.std)
        return (depth / depth.max()).unsqueeze(1)


def main(repository, weights, output):
    import coremltools as ct
    import coremltools.optimize.coreml as cto
    model = DepthModel(repository, weights)
    with torch.no_grad():
        traced = torch.jit.trace(model, torch.rand(1, 3, HEIGHT, WIDTH), check_trace=False)
    converted = ct.convert(
        traced, minimum_deployment_target=ct.target.iOS17, compute_precision=ct.precision.FLOAT16,
        inputs=[ct.ImageType("image", (1, 3, HEIGHT, WIDTH), scale=1 / 255, color_layout=ct.colorlayout.RGB)],
        outputs=[ct.ImageType("depth", color_layout=ct.colorlayout.GRAYSCALE_FLOAT16)], skip_model_load=True)
    eight = cto.OpLinearQuantizerConfig(mode="linear_symmetric", weight_threshold=2048)
    config = cto.OptimizationConfig(op_type_configs={"conv": eight, "linear": eight})
    converted = cto.linear_quantize_weights(converted, config)  # 50MB → 25MB
    converted.short_description = "Depth Anything V2 Small, 1036x784"
    converted.license = "Apache 2.0"
    converted.save(output)


if __name__ == "__main__":
    main(*sys.argv[1:4])
