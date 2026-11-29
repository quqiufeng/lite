#!/bin/sh
# Matcha zh-baker 模型下载（ttsd 默认声源）
# 目录：${LITE_MODELS:-$HOME/models}/sherpa/…，不再写死 /root。
: "${HOME:=/root}"
D="${LITE_MODELS:-$HOME/models}/sherpa/matcha-icefall-zh-baker"
B=https://hf-mirror.com/csukuangfj/matcha-icefall-zh-baker/resolve/main
for f in model-steps-3.onnx tokens.txt lexicon.txt date.fst number.fst phone.fst new_heteronym.fst \
  dict/hmm_model.utf8 dict/idf.utf8 dict/jieba.dict.utf8 dict/user.dict.utf8 dict/stop_words.utf8 \
  dict/pos_dict/char_state_tab.utf8 dict/pos_dict/prob_emit.utf8 dict/pos_dict/prob_start.utf8 dict/pos_dict/prob_trans.utf8; do
  [ -s "$D/$f" ] && continue
  curl -sL -C - --max-time 900 "$B/$f" -o "$D/$f" || echo "FAIL $f"
done
echo DONE > "$HOME/.matcha.done"
