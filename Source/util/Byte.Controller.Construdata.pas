unit Byte.Controller.Construdata;

// Integração Clube Construdata - envio de vendas (Manual de integração com API v1.0 - 14/04/2025)
//
// Endpoint único: POST https://app.clubeconstrudata.com.br/vendas/Grava
// Autenticação:   header "clientId" com o clientId fornecido pelo Clube Construdata.
// Corpo:          { "Vendas": [ { "NrPedido": 123, "Data": "2025-01-01", "Item": [ {...} ] } ] }
// Limites:        até 50 vendas por requisição (a API retorna erro acima disso); itens sem limite.
//                 A classe divide as vendas automaticamente em lotes de até 50 e envia um POST por lote.
// Retorno:        HTTP 200 = dados recebidos; qualquer outro código = mensagem de erro da API.
//
// -----------------------------------------------------------------------------------------------
// DATASETS DE ENTRADA (2 datasets: vendas + itens, ligados pela coluna NRPEDIDO)
// Os nomes das colunas não diferenciam maiúsculas/minúsculas (TDataSet.FindField).
//
//   DataSetVendas - uma linha por venda
//     NRPEDIDO          inteiro (ou texto numérico)  obrigatório, único -> "NrPedido"
//     DATA              data/data-hora               obrigatório        -> "Data" (yyyy-mm-dd)
//
//   DataSetItens - uma linha por item de venda
//     NRPEDIDO          mesmo valor da venda         obrigatório (chave de ligação com a venda)
//     EAN               texto                        -> "EAN" (nulo vira "")
//     DESCRICAOPRODUTO  texto                        -> "descricaoProduto"
//     NCM               texto                        -> "NCM" (8 dígitos viram 9999.9999, ver FormatarNCM)
//     QUANTIDADE        numérico                     -> "Quantidade"   (4 casas)
//     VALORUNITARIO     numérico                     -> "ValorUnitario" (4 casas)
//     VALORTOTAL        numérico                     -> "ValorTotal"    (2 casas)
//
//   Formas aceitas para o dataset de itens:
//     a) Independente (sem MasterSource): deve conter os itens de TODAS as vendas do dataset de
//        vendas, em qualquer ordem. É lido uma única vez. Itens cujo NRPEDIDO não exista no
//        dataset de vendas são ignorados.
//     b) Detalhe (DataSource/MasterSource apontando para o dataset de vendas): a classe percorre as
//        vendas e lê os itens exibidos para cada uma. Nesse modo o DisableControls não é aplicado
//        ao dataset de vendas, pois ele impediria o detalhe de acompanhar o mestre.
//   Toda venda precisa ter ao menos 1 item. Os datasets voltam ao registro em que estavam.
// -----------------------------------------------------------------------------------------------
//
// Exemplo de uso:
//   vConstrudata:= TConstrudata.New
//                    .ClientId('client-id-fornecido-pelo-clube')
//                    .DataSetVendas(qryVendas)
//                    .DataSetItens(qryItens)
//                    .Enviar;
//   if vConstrudata.Sucesso then
//     ShowMessage(vConstrudata.Mensagem)
//   else
//     ShowMessage(vConstrudata.Mensagem);   // detalhe por lote em vConstrudata.Lotes
//
//   Só montar o JSON (sem enviar): TConstrudata.New.DataSetVendas(..).DataSetItens(..).GerarJson
//   e ler Lote(0).Json. Para reenviar um lote que falhou: TConstrudata.New.ClientId(..).EnviarJson(vJson).

interface

uses
  System.Classes, System.SysUtils, System.Math, System.JSON, System.Generics.Collections,
  Data.DB, RESTRequest4D;

const
  C_TIMEOUT          = 60000;
  C_URL              = 'https://app.clubeconstrudata.com.br';
  C_RESOURCE_GRAVA   = 'vendas/Grava';
  C_MAX_VENDAS_LOTE  = 50;
  C_MAX_ERROS_LISTA  = 30;

  //Colunas esperadas nos datasets
  C_CAMPO_NRPEDIDO         = 'NRPEDIDO';
  C_CAMPO_DATA             = 'DATA';
  C_CAMPO_EAN              = 'EAN';
  C_CAMPO_DESCRICAOPRODUTO = 'DESCRICAOPRODUTO';
  C_CAMPO_NCM              = 'NCM';
  C_CAMPO_QUANTIDADE       = 'QUANTIDADE';
  C_CAMPO_VALORUNITARIO    = 'VALORUNITARIO';
  C_CAMPO_VALORTOTAL       = 'VALORTOTAL';

type
  //Resultado de cada requisição (lote de até 50 vendas)
  TConstrudataLote = record
    Lote: Integer;              //1, 2, 3...
    NrPedidos: TArray<Int64>;   //vendas contidas no lote
    Json: String;               //corpo enviado
    Enviado: Boolean;           //houve tentativa de envio
    Sucesso: Boolean;           //HTTP 200
    StatusCode: Integer;        //0 = sem resposta (falha de comunicação)
    Resposta: String;           //conteúdo bruto devolvido pela API
    Mensagem: String;           //resumo legível do resultado
  end;

  iConstrudata = interface
  ['{E57EB317-2CD1-42DA-A33C-197D2B8F744E}']
    function Sucesso: Boolean;
    function Mensagem: String;
    function StatusCode: Integer;
    function RespostaApi: String;
    function ClientId(AValue: String): iConstrudata;
    function BaseURL(AValue: String): iConstrudata;
    function Timeout(AValue: Integer): iConstrudata;
    function VendasPorLote(AValue: Integer): iConstrudata;
    function FormatarNCM(AValue: Boolean): iConstrudata;
    function DataSetVendas(AValue: TDataSet): iConstrudata;
    function DataSetItens(AValue: TDataSet): iConstrudata;
    function GerarJson: iConstrudata;
    function Enviar: iConstrudata;
    function EnviarJson(const AJson: String): iConstrudata;
    function QtdeVendas: Integer;
    function QtdeLotes: Integer;
    function Lote(AIndex: Integer): TConstrudataLote;
    function Lotes: TArray<TConstrudataLote>;
  end;

  TConstrudata = class(TInterfacedObject, iConstrudata)
    private
      FSucesso, FFormatarNCM: Boolean;
      FMsg, FClientId, FBaseURL, FResposta: String;
      FStatusCode, FTimeout, FVendasPorLote, FQtdeVendas: Integer;
      FVendas, FItens: TDataSet;
      FLotes: TArray<TConstrudataLote>;
      constructor Create;
      destructor Destroy; override;
      procedure SetReqResult(ASucesso: Boolean; AMensagem: String);
      procedure LimpaResultado;
      function GetBaseURL: String;
      function ValidaDataSets: Boolean;
      function CamposFaltando(ADataSet: TDataSet; const ACampos: array of String): String;
      function ChaveVenda(ADataSet: TDataSet): String;
      function FormataNCM(const AValue: String): String;
      function MontaItem: TJSONObject;
      procedure CarregaItensPorVenda(AItensPorVenda: TObjectDictionary<String, TJSONArray>);
      function MontaItensVendaAtual(const AChave: String): TJSONArray;
      procedure AdicionaLote(var ALoteJson: TJSONObject; var ANrPedidos: TArray<Int64>);
      function EnviaLote(var ALote: TConstrudataLote): Boolean;
      function ExtraiMensagemErro(const AContent, AStatusText: String): String;
      procedure RestauraPosicao(ADataSet: TDataSet; const ABookmark: TBookmark);
    public
      class function New: iConstrudata;
      function Sucesso: Boolean;
      function Mensagem: String;
      function StatusCode: Integer;
      function RespostaApi: String;
      function ClientId(AValue: String): iConstrudata;
      function BaseURL(AValue: String): iConstrudata;
      function Timeout(AValue: Integer): iConstrudata;
      function VendasPorLote(AValue: Integer): iConstrudata;
      function FormatarNCM(AValue: Boolean): iConstrudata;
      function DataSetVendas(AValue: TDataSet): iConstrudata;
      function DataSetItens(AValue: TDataSet): iConstrudata;
      function GerarJson: iConstrudata;
      function Enviar: iConstrudata;
      function EnviarJson(const AJson: String): iConstrudata;
      function QtdeVendas: Integer;
      function QtdeLotes: Integer;
      function Lote(AIndex: Integer): TConstrudataLote;
      function Lotes: TArray<TConstrudataLote>;
  end;

implementation

{ TConstrudata }

class function TConstrudata.New: iConstrudata;
begin
  Result:= Self.Create;
end;

constructor TConstrudata.Create;
begin
  FSucesso:= False;
  FFormatarNCM:= True;
  FTimeout:= C_TIMEOUT;
  FVendasPorLote:= C_MAX_VENDAS_LOTE;
  FStatusCode:= 0;
  FQtdeVendas:= 0;
end;

destructor TConstrudata.Destroy;
begin
  //Os datasets pertencem ao chamador e não são liberados aqui
  inherited;
end;

procedure TConstrudata.SetReqResult(ASucesso: Boolean; AMensagem: String);
begin
  FSucesso:= ASucesso;
  FMsg:= AMensagem;
end;

procedure TConstrudata.LimpaResultado;
begin
  FLotes:= nil;
  FQtdeVendas:= 0;
  FStatusCode:= 0;
  FResposta:= '';
  SetReqResult(False, '');
end;

function TConstrudata.Sucesso: Boolean;
begin
  Result:= FSucesso;
end;

function TConstrudata.Mensagem: String;
begin
  Result:= FMsg;
end;

function TConstrudata.StatusCode: Integer;
begin
  Result:= FStatusCode;
end;

function TConstrudata.RespostaApi: String;
begin
  Result:= FResposta;
end;

function TConstrudata.ClientId(AValue: String): iConstrudata;
begin
  Result:= Self;
  FClientId:= AValue;
end;

function TConstrudata.BaseURL(AValue: String): iConstrudata;
begin
  Result:= Self;
  FBaseURL:= AValue;
end;

function TConstrudata.Timeout(AValue: Integer): iConstrudata;
begin
  Result:= Self;
  if AValue > 0 then
    FTimeout:= AValue;
end;

//Limitado a 1..50 (máximo aceito pela API)
function TConstrudata.VendasPorLote(AValue: Integer): iConstrudata;
begin
  Result:= Self;
  FVendasPorLote:= EnsureRange(AValue, 1, C_MAX_VENDAS_LOTE);
end;

function TConstrudata.FormatarNCM(AValue: Boolean): iConstrudata;
begin
  Result:= Self;
  FFormatarNCM:= AValue;
end;

function TConstrudata.DataSetVendas(AValue: TDataSet): iConstrudata;
begin
  Result:= Self;
  FVendas:= AValue;
end;

function TConstrudata.DataSetItens(AValue: TDataSet): iConstrudata;
begin
  Result:= Self;
  FItens:= AValue;
end;

function TConstrudata.QtdeVendas: Integer;
begin
  Result:= FQtdeVendas;
end;

function TConstrudata.QtdeLotes: Integer;
begin
  Result:= Length(FLotes);
end;

function TConstrudata.Lote(AIndex: Integer): TConstrudataLote;
begin
  if (AIndex < 0) or (AIndex > High(FLotes)) then
    raise EArgumentOutOfRangeException.CreateFmt('Lote %d inexistente (total: %d).', [AIndex, Length(FLotes)]);
  Result:= FLotes[AIndex];
end;

function TConstrudata.Lotes: TArray<TConstrudataLote>;
begin
  Result:= Copy(FLotes);
end;

//BaseURL informada manualmente tem prioridade (ex.: ambiente de testes)
function TConstrudata.GetBaseURL: String;
begin
  if not FBaseURL.Trim.IsEmpty then
    Result:= FBaseURL.Trim
  else
    Result:= C_URL;
end;

function TConstrudata.CamposFaltando(ADataSet: TDataSet; const ACampos: array of String): String;
var
  vCampo: String;
begin
  Result:= '';
  for vCampo in ACampos do
    if ADataSet.FindField(vCampo) = nil then begin
      if Result <> '' then
        Result:= Result + ', ';
      Result:= Result + vCampo;
    end;
end;

function TConstrudata.ValidaDataSets: Boolean;
var
  vFaltando: String;
begin
  Result:= False;
  if not Assigned(FVendas) then begin
    SetReqResult(False, 'O dataset de vendas não foi informado!');
    Exit;
  end;

  if not Assigned(FItens) then begin
    SetReqResult(False, 'O dataset de itens não foi informado!');
    Exit;
  end;

  if FVendas = FItens then begin
    SetReqResult(False, 'Informe datasets distintos para as vendas e para os itens!');
    Exit;
  end;

  if not FVendas.Active then begin
    SetReqResult(False, 'O dataset de vendas não está aberto!');
    Exit;
  end;

  if not FItens.Active then begin
    SetReqResult(False, 'O dataset de itens não está aberto!');
    Exit;
  end;

  vFaltando:= CamposFaltando(FVendas, [C_CAMPO_NRPEDIDO, C_CAMPO_DATA]);
  if vFaltando <> '' then begin
    SetReqResult(False, 'Coluna(s) ausente(s) no dataset de vendas: ' + vFaltando);
    Exit;
  end;

  vFaltando:= CamposFaltando(FItens, [C_CAMPO_NRPEDIDO, C_CAMPO_EAN, C_CAMPO_DESCRICAOPRODUTO,
    C_CAMPO_NCM, C_CAMPO_QUANTIDADE, C_CAMPO_VALORUNITARIO, C_CAMPO_VALORTOTAL]);
  if vFaltando <> '' then begin
    SetReqResult(False, 'Coluna(s) ausente(s) no dataset de itens: ' + vFaltando);
    Exit;
  end;

  Result:= True;
end;

function TConstrudata.ChaveVenda(ADataSet: TDataSet): String;
begin
  Result:= ADataSet.FieldByName(C_CAMPO_NRPEDIDO).AsString.Trim;
end;

//O exemplo do manual usa o NCM no formato 9999.9999
function TConstrudata.FormataNCM(const AValue: String): String;
var
  vDigitos: String;
  vChar: Char;
begin
  Result:= AValue.Trim;
  if not FFormatarNCM then
    Exit;

  vDigitos:= '';
  for vChar in Result do
    if CharInSet(vChar, ['0'..'9']) then
      vDigitos:= vDigitos + vChar;

  if Length(vDigitos) = 8 then
    Result:= Copy(vDigitos, 1, 4) + '.' + Copy(vDigitos, 5, 4);
end;

//Monta o JSON do item no registro atual do dataset de itens (nomes case-sensitive conforme o manual)
function TConstrudata.MontaItem: TJSONObject;
begin
  Result:= TJSONObject.Create;
  try
    Result.AddPair('EAN', FItens.FieldByName(C_CAMPO_EAN).AsString.Trim);
    Result.AddPair('descricaoProduto', FItens.FieldByName(C_CAMPO_DESCRICAOPRODUTO).AsString.Trim);
    Result.AddPair('NCM', FormataNCM(FItens.FieldByName(C_CAMPO_NCM).AsString));
    Result.AddPair('Quantidade', TJSONNumber.Create(RoundTo(FItens.FieldByName(C_CAMPO_QUANTIDADE).AsFloat, -4)));
    Result.AddPair('ValorUnitario', TJSONNumber.Create(RoundTo(FItens.FieldByName(C_CAMPO_VALORUNITARIO).AsFloat, -4)));
    Result.AddPair('ValorTotal', TJSONNumber.Create(RoundTo(FItens.FieldByName(C_CAMPO_VALORTOTAL).AsFloat, -2)));
  except
    Result.Free;
    raise;
  end;
end;

//Dataset de itens independente: uma única leitura, agrupando os itens por NRPEDIDO
procedure TConstrudata.CarregaItensPorVenda(AItensPorVenda: TObjectDictionary<String, TJSONArray>);
var
  vChave: String;
  vItens: TJSONArray;
begin
  FItens.First;
  while not FItens.Eof do begin
    vChave:= ChaveVenda(FItens);
    if not AItensPorVenda.TryGetValue(vChave, vItens) then begin
      vItens:= TJSONArray.Create;
      AItensPorVenda.Add(vChave, vItens);
    end;
    vItens.AddElement(MontaItem);
    FItens.Next;
  end;
end;

//Dataset de itens vinculado como detalhe: lê os itens exibidos para a venda atual
function TConstrudata.MontaItensVendaAtual(const AChave: String): TJSONArray;
begin
  Result:= TJSONArray.Create;
  try
    FItens.First;
    while not FItens.Eof do begin
      if ChaveVenda(FItens) = AChave then
        Result.AddElement(MontaItem);
      FItens.Next;
    end;
  except
    Result.Free;
    raise;
  end;
end;

//Fecha o lote em montagem: guarda o JSON e libera o objeto
procedure TConstrudata.AdicionaLote(var ALoteJson: TJSONObject; var ANrPedidos: TArray<Int64>);
var
  vLote: TConstrudataLote;
begin
  if not Assigned(ALoteJson) then
    Exit;

  vLote:= Default(TConstrudataLote);
  vLote.Lote:= Length(FLotes) + 1;
  vLote.NrPedidos:= ANrPedidos;
  vLote.Json:= ALoteJson.ToJSON;
  FLotes:= FLotes + [vLote];

  FreeAndNil(ALoteJson);
  ANrPedidos:= nil;
end;

procedure TConstrudata.RestauraPosicao(ADataSet: TDataSet; const ABookmark: TBookmark);
begin
  if (Length(ABookmark) > 0) and ADataSet.Active and ADataSet.BookmarkValid(ABookmark) then
    ADataSet.Bookmark:= ABookmark;
end;

function TConstrudata.GerarJson: iConstrudata;
var
  vItensPorVenda: TObjectDictionary<String, TJSONArray>;
  vChavesLidas: TDictionary<String, Boolean>;
  vErros: TStringList;
  vLoteJson, vVenda: TJSONObject;
  vItens: TJSONArray;
  vPar: TPair<String, TJSONArray>;
  vNrPedidos: TArray<Int64>;
  vBookVendas, vBookItens: TBookmark;
  vChave, vMsg: String;
  vNrPedido: Int64;
  vDetalhe: Boolean;
  vIdx: Integer;
begin
  Result:= Self;
  LimpaResultado;
  if not ValidaDataSets then
    Exit;

  //Itens ligados ao dataset de vendas por MasterSource/DataSource
  vDetalhe:= Assigned(FItens.DataSource);

  vItensPorVenda:= TObjectDictionary<String, TJSONArray>.Create([doOwnsValues]);
  vChavesLidas:= TDictionary<String, Boolean>.Create;
  vErros:= TStringList.Create;
  vLoteJson:= nil;
  vNrPedidos:= nil;
  vBookVendas:= FVendas.Bookmark;
  vBookItens:= FItens.Bookmark;
  if not vDetalhe then
    FVendas.DisableControls;
  FItens.DisableControls;
  try
    try
      if not vDetalhe then
        CarregaItensPorVenda(vItensPorVenda);

      FVendas.First;
      while not FVendas.Eof do begin
        vChave:= ChaveVenda(FVendas);

        if vChave.IsEmpty then
          vErros.Add(Format('Venda no registro %d sem NRPEDIDO.', [FVendas.RecNo]))
        else if not TryStrToInt64(vChave, vNrPedido) then
          vErros.Add(Format('NrPedido "%s" não é numérico.', [vChave]))
        else if vChavesLidas.ContainsKey(vChave) then
          vErros.Add(Format('NrPedido %s repetido no dataset de vendas.', [vChave]))
        else if FVendas.FieldByName(C_CAMPO_DATA).IsNull then
          vErros.Add(Format('NrPedido %s sem DATA.', [vChave]))
        else begin
          vChavesLidas.Add(vChave, True);

          if vDetalhe then
            vItens:= MontaItensVendaAtual(vChave)
          else if vItensPorVenda.ContainsKey(vChave) then begin
            vPar:= vItensPorVenda.ExtractPair(vChave);
            vItens:= vPar.Value;
          end
          else
            vItens:= nil;

          if (not Assigned(vItens)) or (vItens.Count = 0) then begin
            vItens.Free;
            vErros.Add(Format('NrPedido %s sem itens.', [vChave]));
          end
          else begin
            vVenda:= TJSONObject.Create;
            vVenda.AddPair('NrPedido', TJSONNumber.Create(vNrPedido));
            vVenda.AddPair('Data', FormatDateTime('yyyy-mm-dd', FVendas.FieldByName(C_CAMPO_DATA).AsDateTime));
            vVenda.AddPair('Item', vItens);

            if not Assigned(vLoteJson) then begin
              vLoteJson:= TJSONObject.Create;
              vLoteJson.AddPair('Vendas', TJSONArray.Create);
            end;
            vLoteJson.GetValue<TJSONArray>('Vendas').AddElement(vVenda);
            vNrPedidos:= vNrPedidos + [vNrPedido];
            Inc(FQtdeVendas);

            if Length(vNrPedidos) >= FVendasPorLote then
              AdicionaLote(vLoteJson, vNrPedidos);
          end;
        end;

        FVendas.Next;
      end;
      AdicionaLote(vLoteJson, vNrPedidos);

      if vErros.Count > 0 then begin
        vMsg:= '';
        for vIdx:= 0 to Min(vErros.Count, C_MAX_ERROS_LISTA) - 1 do
          vMsg:= vMsg + vErros[vIdx] + sLineBreak;
        if vErros.Count > C_MAX_ERROS_LISTA then
          vMsg:= vMsg + Format('... e mais %d erro(s).', [vErros.Count - C_MAX_ERROS_LISTA]);
        raise Exception.Create('Dados inválidos para envio:' + sLineBreak + vMsg.Trim);
      end;

      if FQtdeVendas = 0 then
        raise Exception.Create('Nenhuma venda encontrada no dataset de vendas.');

      SetReqResult(True, Format('JSON gerado: %d venda(s) em %d lote(s).', [FQtdeVendas, Length(FLotes)]));
    except
      on E: Exception do begin
        FreeAndNil(vLoteJson);
        FLotes:= nil;
        FQtdeVendas:= 0;
        SetReqResult(False, 'Erro:' + sLineBreak + E.Message);
      end;
    end;
  finally
    RestauraPosicao(FVendas, vBookVendas);
    if not vDetalhe then
      RestauraPosicao(FItens, vBookItens);
    FItens.EnableControls;
    if not vDetalhe then
      FVendas.EnableControls;
    vErros.Free;
    vChavesLidas.Free;
    vItensPorVenda.Free;
  end;
end;

//Tenta extrair uma mensagem legível do corpo de erro (formato não definido no manual)
function TConstrudata.ExtraiMensagemErro(const AContent, AStatusText: String): String;
const
  C_CHAVES: array[0..7] of String = ('mensagem', 'Mensagem', 'message', 'Message', 'erro', 'error', 'detail', 'title');
var
  vJson: TJSONValue;
  vChave, vValor: String;
begin
  Result:= AContent.Trim;
  vJson:= TJSONObject.ParseJSONValue(AContent);
  try
    if vJson is TJSONObject then begin
      for vChave in C_CHAVES do
        if TJSONObject(vJson).TryGetValue<String>(vChave, vValor) and (not vValor.Trim.IsEmpty) then begin
          Result:= vValor.Trim;
          Break;
        end;
    end
    else if vJson is TJSONString then
      Result:= TJSONString(vJson).Value.Trim;
  finally
    vJson.Free;
  end;

  if Result.IsEmpty then
    Result:= AStatusText;
end;

function TConstrudata.EnviaLote(var ALote: TConstrudataLote): Boolean;
var
  vResp: IResponse;
begin
  ALote.Enviado:= True;
  ALote.Sucesso:= False;
  ALote.StatusCode:= 0;
  ALote.Resposta:= '';
  try
    vResp:= TRequest.New.BaseURL(GetBaseURL)
              .Timeout(FTimeout)
              .Resource(C_RESOURCE_GRAVA)
              .ContentType('application/json')
              .AcceptEncoding('UTF-8')
              .AddHeader('clientId', FClientId.Trim)
              .AddBody(ALote.Json)
              .Post;

    ALote.StatusCode:= vResp.StatusCode;
    ALote.Resposta:= vResp.Content;
    if vResp.StatusCode = 200 then begin
      ALote.Sucesso:= True;
      ALote.Mensagem:= 'Dados recebidos com sucesso';
    end
    else
      ALote.Mensagem:= 'HTTP ' + IntToStr(vResp.StatusCode) + ': ' + ExtraiMensagemErro(vResp.Content, vResp.StatusText);
  except
    on E: Exception do
      ALote.Mensagem:= 'Falha de comunicação: ' + E.Message;
  end;

  FStatusCode:= ALote.StatusCode;
  FResposta:= ALote.Resposta;
  Result:= ALote.Sucesso;
end;

//Gera o JSON a partir dos datasets e envia todos os lotes (um POST por lote de até 50 vendas).
//Um lote com erro não interrompe os demais; o resultado de cada um fica em Lotes.
function TConstrudata.Enviar: iConstrudata;
var
  vIdx, vQtdeErros, vVendasOk: Integer;
  vErros: String;
begin
  Result:= Self;
  if FClientId.Trim.IsEmpty then begin
    LimpaResultado;
    SetReqResult(False, 'O clientId não foi informado!');
    Exit;
  end;

  GerarJson;
  if not FSucesso then
    Exit;

  vQtdeErros:= 0;
  vVendasOk:= 0;
  vErros:= '';
  for vIdx:= 0 to High(FLotes) do begin
    if EnviaLote(FLotes[vIdx]) then
      Inc(vVendasOk, Length(FLotes[vIdx].NrPedidos))
    else begin
      Inc(vQtdeErros);
      vErros:= vErros + Format('Lote %d (pedidos %d a %d): %s', [FLotes[vIdx].Lote,
        FLotes[vIdx].NrPedidos[0], FLotes[vIdx].NrPedidos[High(FLotes[vIdx].NrPedidos)],
        FLotes[vIdx].Mensagem]) + sLineBreak;
    end;
  end;

  if vQtdeErros = 0 then
    SetReqResult(True, Format('Vendas enviadas com sucesso: %d venda(s) em %d lote(s).', [vVendasOk, Length(FLotes)]))
  else
    SetReqResult(False, 'Erro:' + sLineBreak +
      Format('%d de %d lote(s) com erro (%d venda(s) recebida(s) pela API).', [vQtdeErros, Length(FLotes), vVendasOk]) +
      sLineBreak + vErros.Trim);
end;

//Envia um JSON já montado (ex.: reenvio de Lote(n).Json que falhou)
function TConstrudata.EnviarJson(const AJson: String): iConstrudata;
var
  vLote: TConstrudataLote;
begin
  Result:= Self;
  LimpaResultado;

  if FClientId.Trim.IsEmpty then begin
    SetReqResult(False, 'O clientId não foi informado!');
    Exit;
  end;

  if AJson.Trim.IsEmpty then begin
    SetReqResult(False, 'O JSON de envio não foi informado!');
    Exit;
  end;

  vLote:= Default(TConstrudataLote);
  vLote.Lote:= 1;
  vLote.Json:= AJson;
  EnviaLote(vLote);
  FLotes:= [vLote];

  if vLote.Sucesso then
    SetReqResult(True, vLote.Mensagem)
  else
    SetReqResult(False, 'Erro:' + sLineBreak + vLote.Mensagem);
end;

end.
